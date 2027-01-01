defmodule Samen.Web.Operator.Authz do
  @moduledoc """
  The OPERATOR-plane ROLE authorization gate (T146 / ADR-010 §7.2 hardening).

  ## The hole this closes (dogfood W3-E1, CONFIRMED LIVE)

  Before T146 the operator control plane AUTHENTICATED only — it never checked that the
  authenticated principal actually held OPERATOR authority. `samen_operator_routes/2` emitted a
  bare `live_session` with no `on_mount` hook; `Samen.Web.AuthGate` checked only
  `Samen.Web.Auth.authenticated_user_id/1`; and `Samen.Web.Operator.scope/1` fabricates the actor
  from the MOUNT (the well-known operator org id), NEVER from the session principal. Operator and
  tenant share ONE authn realm, so a plain authenticated TENANT user hitting `/operator/accounts`
  in a correctly-configured prod host got a `200` rendering every OTHER tenant's admin email + org
  + MRR in the clear. The framework carried an `operator_role` primitive
  (`Samen.OperatorPlane.Actor`, used by `Samen.BreakGlass` / `Samen.Automation.Health`) but it was
  never wired to the operator routes — the mount's `:operator_role` was only a display label.

  This module is the missing authorization layer. It derives operator authority from the
  AUTHENTICATED PRINCIPAL (never from the mount) and FAILS CLOSED for anyone who is not an
  operator. It is an `on_mount` hook every operator route carries (attached by
  `samen_operator_routes/2`), so a tenant-user session cannot reach ANY `/operator/*` surface.

  ## The host seam — how a host declares operator authority (fail-CLOSED by default)

  Auth is HOST-OWNED (ADR-029): the framework cannot know which principal is an operator. A host
  declares it through the mount's `:operator_authority` label — an `{mod, fun, args}` MFA
  (the SAME shape `Samen.Web.CurrentOrg` uses for `:authorized_orgs`), called with the
  authenticated principal id APPENDED, returning one of `Samen.OperatorPlane.Actor.roles/0`
  (`:operator_admin | :operator_support | :operator_readonly | :operator_break_glass`) or `nil`.

    * a valid operator role → the principal is an operator → `:cont` (the operator plane renders);
    * `nil`, an unknown/invalid return, an ERRORING resolver, or NO `:operator_authority` seam at
      all → the principal is NOT an operator → `:halt` + redirect to `/login`.

  A host that wires NOTHING gets NO operator access (deny-by-default), never open access. The
  authority is ALWAYS derived from the authenticated principal — this module NEVER fabricates the
  operator identity from the mount.

  ## Dev posture — operator-ROLE authz is NOT bypassed by `auth_required?: false`

  Unlike `Samen.Web.CurrentOrg`/`Samen.Web.AuthGate` (whose AUTHENTICATION relaxes in dev), this
  ROLE gate ALWAYS applies: `resolve_role/2` denies unless the host seam returns an operator role,
  in EVERY environment. Dev CONVENIENCE is opt-in and unmistakably dev-only via `dev_operator_role/2`
  — a NAMED resolver a host/generated router may wire as its `:operator_authority` seam. It grants
  `:operator_admin` ONLY while `auth_required?` is false for the app (dev/test), and `nil`
  (fail-closed) the instant the app is armed for prod. So the exploit is never trivially open in a
  way that could ship: a prod-armed app with a dev seam still refuses every non-operator.
  """
  use Phoenix.Component

  require Ash.Query

  alias Samen.OperatorPlane.Actor
  alias Samen.RowSecurity
  alias Samen.Suite.Names
  alias Samen.Web.{Auth, Mount}
  alias Samen.Web.Reads.Guard

  @roles Actor.roles()
  @default_login_path "/login"

  # The operator roles that may MUTATE through the console. `:operator_readonly`'s contract is "read the operator
  # CRM only" (`Samen.OperatorPlane.Actor`): it may render a page, never write through it.
  @write_roles [:operator_admin, :operator_support]

  @doc "The operator roles that may write through the console (every console write gate reads this one list)."
  @spec write_roles() :: [Actor.operator_role()]
  def write_roles, do: @write_roles

  @doc """
  May this operator role write through the console? `role` is ONLY ever the `:samen_operator_role` assign (derived
  from the authenticated session principal), never a param. `nil`, unknown and read-only roles fail closed.
  """
  @spec write_role?(term()) :: boolean()
  def write_role?(role), do: role in @write_roles

  @doc """
  The `on_mount {Samen.Web.Operator.Authz, :require_operator}` hook `samen_operator_routes/2`
  attaches to the operator `live_session`. Resolves operator authority from the authenticated
  session principal (via the host `:operator_authority` seam) and:

    * `{:cont, socket}` with `:samen_operator_role` assigned — the principal is an operator;
    * `{:halt, redirect}` to the login path — anyone who is NOT an operator (fail CLOSED,
      renders NOTHING).
  """
  @spec on_mount(atom(), map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()} | {:halt, Phoenix.LiveView.Socket.t()}
  def on_mount(:require_operator, _params, session, socket) when is_map(session) do
    mount = Mount.from_session(session["samen_mount"] || %{})
    # a page of a suite that is off is not there, whoever asks
    Samen.Web.SuiteGate.page!(socket.view, mount)
    {role, principal} = authorize(mount, session)

    case role do
      role when role in @roles ->
        # the operator's own language, on a customer's page too
        Samen.Web.Language.put_operator(mount, session)

        {:cont,
         socket
         |> assign(:samen_operator_role, role)
         |> assign_signed_in(mount, principal)
         |> attach_recheck(session)}

      # Nobody is signed in: the sign-in leads back here. Somebody without the role is not sent here again.
      _ ->
        login = login_path(mount)
        {:halt, Phoenix.LiveView.redirect(socket, to: if(principal, do: login, else: Samen.Web.ReturnPath.login(login, socket)))}
    end
  end

  def on_mount(:require_operator, _params, _session, socket) do
    {:halt, Phoenix.LiveView.redirect(socket, to: @default_login_path)}
  end

  # -- an open page keeps the authority it holds only while the person holds it ----------------------------------
  #
  # `on_mount` runs at the mount. A page that stays open sends events and patches, and receives server-driven messages
  # (a player's tick, a broadcast), on the same socket, so the authority is resolved again before each of them (the shape
  # of `Samen.Web.TenantActor.recheck_event/3`, attached with the same `attach_once/4`): a person who no longer holds it is
  # redirected to the sign-in path and nothing of the event, patch or message runs; a role that changed is assigned before
  # the page's own handler reads it. The cost is the authority's own: one session lookup and the membership reads, once per
  # event, patch or message (the mount's own `handle_params` after `on_mount` is not read twice). A nested child view has
  # its own socket, so it guards its own events and messages; it takes no `handle_params` hook (a child view has none, and
  # a socket with no router never patches).
  @event_hook :samen_operator_authz_event
  @info_hook :samen_operator_authz_info
  @params_hook :samen_operator_authz_params

  # What the lookup reads from the session: the mount, the framework session token and the legacy key of a host with its
  # own sign-in. Nothing else of the session is kept on the socket.
  @session_keys ["samen_mount", "samen_session_token", "samen_current_user"]

  defp attach_recheck(socket, session) do
    socket =
      socket
      |> assign(:samen_operator_session, Map.take(session, @session_keys))
      |> assign(:samen_operator_fresh, true)
      |> Samen.Web.TenantActor.attach_once(@event_hook, :handle_event, &__MODULE__.recheck_event/3)
      |> Samen.Web.TenantActor.attach_once(@info_hook, :handle_info, &__MODULE__.recheck_info/2)

    if is_pid(socket.parent_pid) or is_nil(socket.router),
      do: socket,
      else: Samen.Web.TenantActor.attach_once(socket, @params_hook, :handle_params, &__MODULE__.recheck_params/3)
  end

  @doc false
  def recheck_event(_event, _params, socket), do: recheck(socket)

  @doc false
  def recheck_info(_message, socket), do: recheck(socket)

  @doc false
  # The first `handle_params` after `on_mount` is the mount's own: the authority was just resolved.
  def recheck_params(_params, _uri, %{assigns: %{samen_operator_fresh: true}} = socket),
    do: {:cont, assign(socket, :samen_operator_fresh, false)}

  def recheck_params(_params, _uri, socket), do: recheck(socket)

  defp recheck(%{assigns: %{samen_operator_session: session}} = socket) do
    mount = Mount.from_session(session["samen_mount"] || %{})
    {role, _principal} = authorize(mount, session)

    case role do
      role when role in @roles -> {:cont, assign(socket, :samen_operator_role, role)}
      _ -> {:halt, Phoenix.LiveView.redirect(socket, to: login_path(mount))}
    end
  end

  # Fail closed: a socket that holds no session to resolve again is nobody.
  defp recheck(socket), do: {:halt, Phoenix.LiveView.redirect(socket, to: @default_login_path)}

  @doc """
  The operator role the AUTHENTICATED principal holds on this `mount`, or `nil` (NOT an operator).

  Derives the principal id from the SIGNED session (`principal_id/2` — never a query param), then calls the host
  `:operator_authority` MFA with it appended. Validates the return is a real operator role. Fail-CLOSED: no seam, an
  error, or a non-role return → `nil`. The mount is consulted ONLY for the host seam and for which session the principal
  is read from — the operator IDENTITY is the session principal.
  """
  @spec resolve_role(Mount.t() | nil, map()) :: Actor.operator_role() | nil
  def resolve_role(%Mount{} = mount, session) when is_map(session),
    do: role_for(mount, safe_principal_id(mount, session))

  def resolve_role(_mount, _session), do: nil

  @doc """
  The operator role the host's app-env authority (`config otp_app, :operator_authority`, the conn-level twin of the mount
  label) gives `principal_id`, or `nil`. The conn gate (`Samen.Web.AuthGate`) and the home page ask it. Fail-CLOSED: no
  resolver, an error or a non-role return is `nil`; a raising resolver is reported by name and exception module (`tag` names the caller: the conn gate passes
  `:auth_gate_operator_role`).
  """
  @spec app_role(atom(), String.t() | nil, atom()) :: Actor.operator_role() | nil
  def app_role(otp_app, principal_id, tag \\ :operator_app_role) when is_atom(otp_app),
    do: authority_role(Application.get_env(otp_app, :operator_authority), principal_id, tag)

  @doc """
  The id of the signed-in principal the operator authority is asked about.

  A mount that names its Identity namespace (`:identity_namespace` label, as every generated app's operator mount does)
  has ONE principal: the person of the live framework session (`samen_session_token`), the same person the tenant pages
  resolve. The legacy `samen_current_user` key is not read on such a mount, so a session that carries only that key has
  no operator authority. A mount without the label belongs to a host that brings its own sign-in (the legacy key is
  what it sets) and keeps the key it reads.
  """
  @spec principal_id(Mount.t() | nil, map()) :: String.t() | nil
  def principal_id(%Mount{} = mount, session) when is_map(session) do
    if is_nil(Mount.label(mount, :identity_namespace, nil)),
      do: Auth.authenticated_user_id(session),
      else: Samen.Web.CurrentOrg.spine_principal_id(mount, session)
  end

  def principal_id(_mount, _session), do: nil

  @doc """
  The operator authority a generated app wires (`config :otp_app, :operator_authority` and the operator mount's
  `:operator_authority` label: `{Samen.Web.Operator.Authz, :operator_org_member_role, [otp_app, Namespace]}`).

  Armed (`auth_required?`), the role is `:operator_admin` for a principal whose ACTIVE membership in EXACTLY the
  organisation `config otp_app, :operator_org_id` names has the `:owner` or `:admin` role; for everyone else it is `nil`
  (fail closed): a membership in any other organisation, with any role, gives none; an operator organisation that is not
  configured gives none to anybody; a role below admin gives none; a row that stands for a customer's contact (an
  `acct:` handle) gives none with any role. The answer is read at every request, and again before each event and patch of an open page, so a membership that
  is removed stops the next request or action. Not armed (development and test), it is the dev grant of
  `dev_operator_role/2`.
  """
  @spec operator_org_member_role(atom(), module(), String.t() | nil) :: :operator_admin | nil
  def operator_org_member_role(otp_app, namespace, principal_id) when is_atom(otp_app) and is_atom(namespace) do
    if Samen.Web.TenantGate.armed?(otp_app),
      do: membership_role(otp_app, namespace, principal_id),
      else: dev_operator_role(otp_app)
  end

  defp membership_role(otp_app, namespace, principal_id) when is_binary(principal_id) do
    case Application.get_env(otp_app, :operator_org_id) do
      org_id when is_binary(org_id) and org_id != "" ->
        mods = %{user: Names.resource(namespace, User), membership: Names.resource(namespace, Membership)}

        case Samen.Auth.OrgActor.resolve(mods, principal_id, org_id) do
          {:ok, %{role: role, user_id: user_id}} -> if team_member?(mods.user, user_id), do: operator_role(role)
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp membership_role(_otp_app, _namespace, _principal_id), do: nil

  # The operator's organisation also holds a user row for each customer's contact (the accounts list shows them): such a
  # row is never one of the operator's own people. A failed read is "no".
  defp team_member?(user, user_id) do
    # text: for whoever reads the code
    RowSecurity.across("the operator organization's own people", fn ->
      user
      |> Ash.Query.filter(id == ^user_id)
      |> Ash.Query.ensure_selected([:handle])
      |> Ash.Query.limit(1)
      |> Ash.read(authorize?: false)
      |> case do
        {:ok, [row]} -> not Samen.Web.Operator.Reads.contact_handle?(row.handle)
        _ -> false
      end
    end)
  end

  defp operator_role(role) do
    if role in Samen.Scope.Role.operator_console_roles(), do: :operator_admin, else: nil
  end

  @doc """
  A NAMED, opt-in DEV operator-authority resolver a host/generated router may wire as its
  `:operator_authority` seam (`{Samen.Web.Operator.Authz, :dev_operator_role, [otp_app]}`).

  Grants `:operator_admin` ONLY while `auth_required?` is false for `otp_app` (dev/test) so the
  dogfood operator console works without a login; returns `nil` (fail CLOSED) the instant the app
  is armed for prod (`config otp_app, auth_required?: true`). Unmistakably dev-only by name — a
  real deploy replaces it with a resolver that consults the operator roster / membership.
  """
  @spec dev_operator_role(atom(), String.t() | nil) :: :operator_admin | nil
  def dev_operator_role(otp_app, _principal_id \\ nil) when is_atom(otp_app) do
    if Samen.Web.TenantGate.armed?(otp_app), do: nil, else: :operator_admin
  end

  # -- internals --------------------------------------------------------------

  # The role and the principal of this session on this mount.
  defp authorize(mount, session) do
    principal = safe_principal_id(mount, session)
    {role_for(mount, principal), principal}
  end

  defp role_for(%Mount{} = mount, principal_id),
    do: authority_role(authority_mfa(mount), principal_id, :operator_authz_resolve_role)

  # THE place the authority rules live, for the mount hook and the conn gate alike: the seam is an `{mod, fun, args}`, it is
  # called with the principal id APPENDED, the answer must be one of the operator roles, and anything else (no seam, an
  # error, a non-role) is `nil`. Fail-CLOSED: a raising seam is an OUTAGE the host operator must be able to see, so it is
  # reported (by `tag` and exception module) and is not an operator.
  defp authority_role({mod, fun, args}, principal_id, tag) when is_atom(mod) and is_atom(fun) and is_list(args) do
    validate_role(apply(mod, fun, args ++ [principal_id]))
  rescue
    e ->
      Guard.report(tag, nil, e)
      nil
  end

  defp authority_role(_no_seam, _principal_id, _tag), do: nil

  # A principal that cannot be read (a failing session lookup) is nobody: the same fail-closed answer, reported.
  defp safe_principal_id(mount, session) do
    principal_id(mount, session)
  rescue
    e ->
      Guard.report(:operator_authz_resolve_role, nil, e)
      nil
  end

  # A mount with an Identity namespace signs people in through the framework session: the console's pages show who is
  # signed in (the account footer) from the person the authority resolved.
  defp assign_signed_in(socket, mount, principal) do
    if is_binary(principal) and not is_nil(Mount.label(mount, :identity_namespace, nil)),
      do: socket |> assign(:samen_operator_id, principal) |> assign(:samen_tenant_principal, principal),
      else: socket
  end

  defp authority_mfa(%Mount{} = mount), do: Mount.label(mount, :operator_authority, nil)

  defp validate_role(role) when role in @roles, do: role
  defp validate_role(_), do: nil

  defp login_path(%Mount{} = mount), do: Mount.label(mount, :login_path, @default_login_path)
end
