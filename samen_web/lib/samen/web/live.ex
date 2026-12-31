defmodule Samen.Web.Live do
  @moduledoc """
  Shared plumbing for the framework LiveViews: reading the `Samen.Web.Mount` out of the
  `live_session` session and assigning it (ADR-009 §3.5).

  The router macro (`Samen.Web.Router.samen_module_routes/3`) threads the mount through
  `live_session session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)}`, so it is
  present on BOTH the initial dead render and the websocket reconnect. Every framework
  LiveView calls `assign_mount/2` first thing in `mount/3` to rebuild the struct once.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  @doc """
  Read the `"samen_mount"` value from the session, rebuild the `Samen.Web.Mount` struct,
  and assign it as `:samen_mount`. A missing/blank session (e.g. an isolated component
  test that mounts without the router) is tolerated by leaving `:samen_mount` unset — but
  the framework routes always populate it.
  """
  # `account: false` opts the page out of the footer's account read: a page that shows no account footer, or that reads the
  # same person, role and organisation for its own content (the home page, the setup wizard), so each page has ONE source.
  def assign_mount(socket, session, opts \\ [])

  def assign_mount(socket, %{"samen_mount" => raw} = session, opts) when is_map(raw) do
    mount = Samen.Web.Mount.from_session(raw)
    Samen.Web.Rows.of_mount(mount)

    socket
    |> assign(:samen_mount, stash_principal(mount, socket.assigns[:samen_tenant_principal], socket.router))
    |> assign(:samen_acting_as, Samen.Web.CurrentOrg.acting_as?(session))
    |> attach_account_hook(Keyword.get(opts, :account, true))
  end

  def assign_mount(socket, _session, _opts), do: socket

  # The sidebar footer's account (name, role, organisation) is resolved HERE, once per page mount and per change of the
  # organisation or the person, before the page's own `handle_params/3`: one place for every page, so no page reads it and
  # a re-render that changes neither reads nothing. A render with no router has no `handle_params` stage and no footer data.
  # Not attached: with no router (no `handle_params` stage), on a nested child LiveView (`live_render` inside a page: its
  # parent owns the page and its footer, as the replay recorder does), or when the page opted out.
  defp attach_account_hook(%{router: nil} = socket, _account?), do: socket
  defp attach_account_hook(%{parent_pid: pid} = socket, _account?) when is_pid(pid), do: socket
  defp attach_account_hook(socket, false), do: socket

  defp attach_account_hook(socket, true),
    do: Phoenix.LiveView.attach_hook(socket, :samen_account_footer, :handle_params, &__MODULE__.refresh_account/3)

  @doc false
  def refresh_account(params, _uri, socket) do
    {:cont, load_account(socket, Samen.Web.CurrentOrg.reresolve(socket, params))}
  end

  @doc false
  # Resolve the account for `org_id` unless it is the one already held for this organisation and person.
  def load_account(%{assigns: %{samen_mount: %Samen.Web.Mount{} = mount}} = socket, org_id) do
    principal = Samen.Web.Mount.label(mount, Samen.Web.TenantRole.principal_label(), nil)
    key = {org_id, principal}

    if socket.assigns[:samen_account_key] == key do
      socket
    else
      if Samen.UI.Nav.account_signed_in?(mount),
        do: :telemetry.execute([:samen, :web, :account, :load], %{count: 1}, %{org_id: org_id})

      account = Samen.UI.Nav.account(mount, org_id)
      labels = Map.put(mount.labels || %{}, Samen.UI.Nav.account_label(), {org_id, account})
      assign(socket, samen_account_key: key, samen_mount: %{mount | labels: labels})
    end
  end

  def load_account(socket, _org_id), do: socket

  # ADR-045 §4.4 (S1a) — stash the request's authenticated principal (pinned in assigns by
  # `Samen.Web.TenantAuthz`'s `on_mount`, which runs before this) onto the mount, so the 2-arity
  # tenant `write_scope(mount, org_id)` helpers derive the REAL `Identity.Membership` role on an
  # armed host with no per-call-site threading. Runtime-only: this mount is assigned, never
  # re-serialized into the session (`Mount.to_session/1` runs only at router-compile time). A nil
  # principal (the disarmed dev posture) leaves the write scope at its byte-identical `:admin`.
  # The page's ROUTER is stashed the same way (runtime only): a sidebar asks it which surfaces are mounted and where the
  # sign-out route is (`Samen.UI.Nav`), so there is no hand-kept list that can disagree with the routes.
  defp stash_principal(%Samen.Web.Mount{} = mount, principal, router) do
    labels =
      (mount.labels || %{})
      |> Map.put(Samen.Web.TenantRole.principal_label(), principal)
      |> Map.put(Samen.UI.Nav.router_label(), router)

    %{mount | labels: labels}
  end

  @doc """
  The client IP for a LiveView surface, for per-IP rate limiting (ADR-038 §6.3; T103).

  Reads `:peer_data` from `get_connect_info/2` — available on the CONNECTED socket when
  the host endpoint declares `connect_info: [:peer_data]` on its live socket (the submit
  that a rate limit guards fires over the connected socket). When it is unavailable
  (disconnected dead render, or a host that did not opt into `:peer_data`), it returns
  `"unknown"`: the per-IP limit then degrades to a single shared bucket — a STRICTER
  (global) bound, never a weaker one, so the brute-force control fails safe.
  """
  def client_ip(socket) do
    case peer_data(socket) do
      %{address: address} when is_tuple(address) -> address |> :inet.ntoa() |> to_string()
      _ -> "unknown"
    end
  end

  # `get_connect_info/2` raises outside the mount lifecycle (e.g. a unit test that calls
  # `mount/3` on a synthetic socket) and returns nil on a disconnected dead render or a
  # host that did not opt into `:peer_data`. Either way we want the safe `"unknown"`
  # fallback (a stricter, global per-IP bucket), never a crash.
  defp peer_data(socket) do
    Phoenix.LiveView.get_connect_info(socket, :peer_data)
  rescue
    _ -> nil
  end
end
