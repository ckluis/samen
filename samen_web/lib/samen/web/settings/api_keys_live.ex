defmodule Samen.Web.Settings.ApiKeysLive do
  @moduledoc """
  The framework API-KEYS settings LiveView (WS-E E5.2; ADR-029; AC-G18-3/4) — mounted
  at `/settings/api-keys` by `Samen.Web.Router.samen_settings_routes/3`.

  List own org's keys · mint (show-once) · revoke, over `Samen.Web.Settings.ApiKeys`.
  The raw key is shown EXACTLY ONCE in the mint response and never again — the DB
  stores only `token_digest`. Minted authority is bounded by the minter's role ceiling
  (`effective_scopes/2`). Mint/revoke are tenant-plane, admin-gated (the `ApiKey` create
  policy); an operator-plane view is read-only.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Settings.Live, only: [settings_sidebar: 1, operator_plane?: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Settings.ApiKeys
  alias Samen.Web.Settings.Reads
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    socket = Reads.assign_principal(socket, params, session)
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)
    user_id = Reads.current_user_id(mount, params, session)

    {:ok,
     socket
     |> assign(return_to: nil, minted_key: nil, mint_error: nil)
     |> LoadOnce.mounted(session, {org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    user_id = Samen.Web.Settings.Reads.reresolve_user(socket, params, org_id)

    {:noreply,
     socket
     |> assign(return_to: return_path(uri))
     |> LoadOnce.params({org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @doc false
  def load(socket, org_id, user_id) do
    socket = assign(socket, org_id: org_id, user_id: user_id, keys: [], keys_failed: false)

    if is_nil(org_id) do
      assign(socket, acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    else
      # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`). A denial or a failed lookup is
      # a STATE of the page: no key is listed, none can be minted or revoked.
      case TenantActor.assign_actor(socket, org_id) do
        {:ok, socket} -> load_keys(socket, socket.assigns.samen_mount, socket.assigns.acting_scope)
        {:refused, socket} -> socket
      end
    end
  end

  defp load_keys(socket, mount, scope) do
    # A FAILED list read is the error state (retry), never "No API keys yet.".
    case ApiKeys.list_result(mount, scope) do
      {:ok, keys} -> assign(socket, keys: keys)
      {:error, :forbidden} -> socket
      {:error, :unavailable} -> assign(socket, keys_failed: true)
    end
  end

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _, user_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: assign(socket, keys: [], keys_failed: false, minted_key: nil, mint_error: nil)

  @impl true
  TenantActor.refuse_events(["mint", "revoke", "dismiss_key"])

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  def handle_event("mint", %{"key" => params}, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns
    user_id = TenantActor.acting_user_id(socket)

    cond do
      operator_plane?(mount) -> {:noreply, assign(socket, mint_error: gettext("API keys are minted on the tenant plane."))}
      # Minting is an admin's (the kernel's `ApiKey` create policy); the handler checks it itself.
      not TenantActor.admin?(socket) -> {:noreply, assign(socket, mint_error: gettext("Mint refused (admin role required)."))}
      true -> do_mint(socket, mount, org_id, user_id, params)
    end
  end

  def handle_event("revoke", %{"id" => key_id}, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns
    user_id = TenantActor.acting_user_id(socket)

    # Revoking is an admin's (the kernel's `ApiKey` update policy); the handler checks the role the guard resolved for this
    # event itself, and the operator plane has nothing to revoke.
    if operator_plane?(mount) or not TenantActor.admin?(socket) do
      {:noreply, refuse_revoke(socket, mount)}
    else
      # PP-6 (Batch 2 TENANT-ROLE): revoke sets `revoked_at` via the admin-gated `ApiKey.:update`
      # policy (`RoleAtLeast(:admin)`). Resolve the REAL per-org membership role — the SAME
      # pattern `do_mint/5` already uses in this file — instead of the synthetic `:member`
      # `Mount.scope/2` default. With the real role a genuine admin/owner CAN revoke a
      # leaked key; a member is correctly denied. (Previously the hardcoded `:member` scope
      # silently DENIED every revoke, for every role including owners.)
      # A revoke of a (possibly leaked) key must never fail silently: say so, and re-read so the
      # list shows the key's REAL state.
      error =
        case membership(mount, org_id, user_id) do
          {:ok, membership} ->
            case ApiKeys.revoke(mount, admin_scope(user_id, org_id, membership.role), key_id) do
              {:ok, _view} -> nil
              # Already gone: nothing to revoke (the list below shows the truth).
              {:error, :not_found} -> nil
              _ -> gettext("Couldn't revoke that key — it is still active. Try again.")
            end

          {:error, :not_found} ->
            gettext("No membership in context — cannot revoke.")

          {:error, :unavailable} ->
            gettext("Couldn't revoke that key — it is still active. Try again.")
        end

      {:noreply, load(assign(socket, minted_key: nil, mint_error: error), org_id, user_id)}
    end
  end

  def handle_event("dismiss_key", _params, socket) do
    {:noreply, assign(socket, minted_key: nil)}
  end

  defp refuse_revoke(socket, mount) do
    if operator_plane?(mount), do: socket, else: assign(socket, mint_error: gettext("Revoke refused (admin role required)."))
  end

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:minted_key, fn -> nil end)
      |> assign_new(:mint_error, fn -> nil end)

    ~H"""
    <div id="settings-api-keys">
      <.app_shell>
        <:sidebar>
          <.settings_sidebar mount={@samen_mount} org_id={@org_id} user_id={@user_id} active={:api_keys} />
        </:sidebar>

        <.topbar title={gettext("API keys")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Settings"), gettext("API keys")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% is_nil(@org_id) -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("API keys")} nothing={gettext("there are no API keys to show")} />
        <% true -> %>
          <div class="wrap">
            <div id="api-keys-panel">
              <%= if @minted_key do %>
                <div id="api-key-minted" style="border:1px solid #15803D;padding:12px;border-radius:6px;margin-bottom:14px">
                  <strong>{gettext("Copy your new key now — it is shown only once.")}</strong>
                  <pre id="api-key-raw" style="margin:8px 0;user-select:all">{@minted_key.raw}</pre>
                  <button type="button" phx-click="dismiss_key" class="btn" id="api-key-dismiss">{gettext("Done")}</button>
                </div>
              <% end %>

              <p :if={@mint_error} id="api-key-error" style="color:#B91C1C">{@mint_error}</p>

              <%= if @can_admin do %>
                <form id="api-key-mint-form" phx-submit="mint" style="margin-bottom:16px">
                  <fieldset style="border:0;padding:0">
                    <legend style="font-weight:600;font-size:13px">{gettext("Mint a key")}</legend>
                    <label style="margin-right:12px">
                      <input type="checkbox" name="key[read]" value="1" checked /> {gettext("read")}
                    </label>
                    <label style="margin-right:12px">
                      <input type="checkbox" name="key[write]" value="1" /> {gettext("write")}
                    </label>
                    <.button type="submit" variant="primary" id="api-key-mint">{gettext("Mint key")}</.button>
                  </fieldset>
                  <p style="color:var(--muted);font-size:12px;margin-top:4px">
                    {gettext("Authority is bounded by your role — a viewer cannot mint a write key.")}
                  </p>
                </form>
              <% end %>
              <p :if={operator_plane?(@samen_mount)} id="api-key-operator-note" style="color:var(--muted)">
                {gettext("Minting and revoking are tenant-plane actions.")}
              </p>

              <table id="api-keys-table" class="tbl">
                <thead>
                  <tr>
                    <th scope="col">{gettext("Key")}</th>
                    <th scope="col">{gettext("Plane")}</th>
                    <th scope="col">{gettext("Scopes")}</th>
                    <th scope="col">{gettext("Minter role")}</th>
                    <th scope="col">{gettext("Status")}</th>
                    <th scope="col"></th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={k <- @keys} class="api-key-row" id={"api-key-#{k.id}"}>
                    <td><code>{k.digest_prefix}…</code></td>
                    <td>{Samen.UI.Names.name(k.plane)}</td>
                    <td style="font-size:12px">{format_scopes(k.scopes)}</td>
                    <td>{Samen.UI.Names.name(k.minter_role)}</td>
                    <td>
                      <span class={if k.revoked?, do: "status-pill status-revoked", else: "status-pill status-active"}>
                        {if k.revoked?, do: gettext("revoked"), else: gettext("active")}
                      </span>
                    </td>
                    <td>
                      <button
                        :if={not k.revoked? and @can_admin}
                        type="button"
                        phx-click="revoke"
                        phx-value-id={k.id}
                        class="btn"
                        id={"api-key-revoke-#{k.id}"}
                      >
                        {gettext("Revoke")}
                      </button>
                    </td>
                  </tr>
                  <tr :if={@keys == [] and not @keys_failed}>
                    <td colspan="6" style="color:var(--muted)">{gettext("No API keys yet.")}</td>
                  </tr>
                  <tr :if={@keys_failed} id="api-keys-unavailable">
                    <td colspan="6">
                      <.error_state class="api-keys-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- private -----------------------------------------------------------------

  defp do_mint(socket, mount, org_id, user_id, params) do
    with {:ok, membership} <- membership(mount, org_id, user_id),
         scope <- admin_scope(user_id, org_id, membership.role),
         {:ok, raw, row} <-
           ApiKeys.mint(mount, scope,
             membership_id: membership.id,
             minter_role: membership.role,
             plane: :tenant,
             scopes: requested_scopes(params)
           ) do
      {:noreply,
       socket
       |> assign(
         minted_key: %{raw: raw, digest_prefix: String.slice(row.token_digest, 0, 12)},
         mint_error: nil
       )
       |> load(org_id, user_id)}
    else
      {:error, :not_found} ->
        {:noreply, assign(socket, mint_error: gettext("No membership in context — cannot mint."))}

      # The lookup / write itself failed (not a refusal): say so, value-free — no key was minted.
      {:error, :unavailable} ->
        {:noreply, assign(socket, mint_error: gettext("Couldn't mint a key right now. Nothing was created — try again."))}

      {:error, :no_scopes} ->
        {:noreply,
         assign(socket,
           mint_error: gettext("Choose at least one scope (read or write): a key with no scopes cannot do anything. Nothing was created.")
         )}

      {:error, {:invalid_scopes, _reason}} ->
        {:noreply, assign(socket, mint_error: gettext("Those scopes are not valid for this app. Nothing was created."))}

      {:error, _reason} ->
        {:noreply, assign(socket, mint_error: gettext("Mint refused (admin role required)."))}
    end
  end

  # The person's own membership row (the minter ceiling and its id): the lookup that yields the role the key is minted with.
  defp membership(mount, org_id, user_id) when is_binary(org_id) and is_binary(user_id) do
    scope = Mount.scope(mount, org_id)
    Reads.current_membership_result(mount, scope, user_id, org_id)
  end

  defp membership(_mount, _org_id, _user_id), do: {:error, :not_found}

  # The current admin's own actor — a tenant-plane scope carrying the membership role,
  # so the ApiKey create policy (admin+) sees the real minter authority.
  defp admin_scope(user_id, org_id, role) do
    %Samen.Scope{
      actor: %{
        id: user_id,
        org_id: org_id,
        role: role,
        kind: :tenant,
        plane: :tenant
      }
    }
  end

  defp requested_scopes(params) do
    actions =
      [{"read", :read}, {"write", :write}]
      |> Enum.filter(fn {k, _} -> Map.get(params, k) in ["1", "true", "on"] end)
      |> Enum.map(&elem(&1, 1))

    if actions == [], do: %{}, else: %{all: actions}
  end

  defp format_scopes(scopes) when scopes == %{}, do: "—"

  defp format_scopes(scopes) when is_map(scopes) do
    Enum.map_join(scopes, "; ", fn {family, actions} ->
      "#{Samen.UI.Names.name(family)}: #{Enum.map_join(actions, ",", &Samen.UI.Names.name/1)}"
    end)
  end

  defp format_scopes(_), do: "—"
end
