defmodule Samen.Web.Auth.ConfirmLive do
  @moduledoc """
  A2 — Email verification consume loop (ADR-035 §5 A2). Mounted at
  `GET /verify/:token` by `Samen.Web.Router.samen_auth_routes/1`. **Pre-actor
  public** (ADR-035 §6): no org data rendered.

  Opening the link changes nothing: a mail program that looks at links beforehand must not answer for the person, and the page
  mounts twice in a browser (ADR-042). The page looks whether the link is still good (`Samen.Identity.Confirm.open?/2`, reads only)
  and shows a button; the button posts to `Samen.Web.Auth.AccountController.confirm_email/2`, the one place the token is consumed
  (single-use, expiring), which redirects back to a NON-secret `?verified=1` / `?verified=no_sign_in` / `?error=invalid_token`
  status flag. It is a plain form, so it works without JavaScript. A token that was never real, was used or has expired gets the
  SAME "this link is invalid or has expired" copy: no distinguishing oracle.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Identity.Confirm
  alias Samen.Web.Mount

  # Status-flag render clauses (the redirect target): the flag is read before the token.
  @impl true
  def mount(%{"verified" => flag}, session, socket) when flag in ["1", "no_sign_in"],
    do: {:ok, socket |> Samen.Web.Live.assign_mount(session) |> assign(state: :verified, no_sign_in?: flag == "no_sign_in")}

  def mount(%{"error" => _code}, session, socket), do: {:ok, socket |> Samen.Web.Live.assign_mount(session) |> assign(state: :invalid)}

  def mount(%{"token" => token}, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    open? = Confirm.open?(mods(socket.assigns.samen_mount, socket), token)
    {:ok, assign(socket, state: if(open?, do: :open, else: :invalid), token: token)}
  end

  @doc "The page's path for `mount` and `token`."
  @spec path(Mount.t(), String.t()) :: String.t()
  def path(%Mount{} = mount, token), do: "#{Mount.label(mount, :verify_path, "/verify")}/#{token}"

  @doc false
  # `source` is the page's socket or the request's conn.
  def mods(%Mount{} = mount, source) do
    %{
      credential: Mount.resource(mount, Credential),
      auth_token: Mount.resource(mount, AuthToken),
      # ADR-035 §5 A10 (T09) — optional notify seam (`Samen.Identity.Confirm`'s
      # `mods[:user]`): wires the real `/verify/:token` surface to the
      # welcome notification, in addition to the existing `email_verified` audit.
      user: Mount.resource(mount, User),
      user_identity: Mount.resource(mount, UserIdentity),
      session: Mount.resource(mount, Session),
      on_sessions_revoked: &disconnect(source, &1),
      repo: mount.repo
    }
  end

  defp disconnect(%Phoenix.LiveView.Socket{endpoint: endpoint}, digests), do: Samen.Web.Auth.SessionSockets.disconnect(endpoint, digests)
  defp disconnect(conn, digests), do: Samen.Web.Auth.SessionSockets.disconnect(conn, digests)

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="auth-confirm" class="wrap" style="max-width:420px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <%= case @state do %>
          <% :open -> %>
            <h2 style="margin:0 0 4px">{gettext("Confirm your email address")}</h2>
            <p style="margin:0 0 14px;color:var(--muted)">{gettext("One click, and your address is confirmed.")}</p>
            <form id="confirm-form" method="post" action={path(@samen_mount, @token)}>
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(path(@samen_mount, @token))} />
              <button type="submit" class="btn primary" id="confirm-submit">{gettext("Confirm my address")}</button>
            </form>
          <% :verified -> %>
            <h2 id="confirm-ok" style="margin:0 0 4px">{gettext("Email verified")}</h2>
            <p style="margin:0;color:var(--muted)">
              {gettext("Your email address is confirmed — you're all set.")}
            </p>
            <p :if={@no_sign_in?} id="confirm-no-sign-in" style="margin:12px 0 0">
              {gettext("Sign in with your identity provider, or set a password with \"Forgot password\".")}
            </p>
            <p style="margin:16px 0 0"><a href={Mount.label(@samen_mount, :login_path, "/login")} id="confirm-sign-in">{gettext("Sign in")}</a></p>
          <% :invalid -> %>
            <h2 id="confirm-error-title" style="margin:0 0 4px">{gettext("Couldn't verify this link")}</h2>
            <p id="confirm-error" style="margin:0;color:#B91C1C">{gettext("This link is invalid or has expired.")}</p>
        <% end %>
      </div>
    </div>
    """
  end
end
