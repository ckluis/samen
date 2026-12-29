defmodule Samen.Web.Auth.EmailChangeLive do
  @moduledoc false
  # Where the link to a new sign-in address leads: `GET /email/:token` (`samen_auth_routes`). Nobody has to be signed in, and the page names no
  # account and no address.
  #
  # Opening the link changes nothing: a mail program that looks at links beforehand must not answer for the person. The button posts to
  # `Samen.Web.Auth.EmailChangeController`.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Identity.EmailChange
  alias Samen.Web.{Mount, Outcome}

  @impl true
  def mount(%{"token" => token} = params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    mount = socket.assigns.samen_mount

    state =
      case Outcome.code(socket, :email_change, nil, params) do
        nil -> if EmailChange.open?(mods(mount), token), do: "open", else: "invalid_token"
        code -> code
      end

    {:ok, assign(socket, state: state, token: token)}
  end

  @doc false
  def mods(%Mount{} = mount) do
    %{
      credential: Mount.resource(mount, Credential),
      user: Mount.resource(mount, User),
      membership: Mount.resource(mount, Membership),
      auth_token: Mount.resource(mount, AuthToken),
      repo: mount.repo
    }
  end

  @doc "The page's path for `mount` and `token`."
  @spec path(Mount.t(), String.t()) :: String.t()
  def path(%Mount{} = mount, token), do: "#{Mount.label(mount, :email_change_path, "/email")}/#{token}"

  @impl true
  def render(assigns) do
    ~H"""
    <div id="auth-email-change" class="wrap" style="max-width:420px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("New sign-in address")}</h2>
        <%= case @state do %>
          <% "open" -> %>
            <p style="color:var(--muted)">{gettext("From now on you sign in with the address this link was sent to.")}</p>
            <form id="email-change-form" method="post" action={path(@samen_mount, @token)}>
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(path(@samen_mount, @token))} />
              <button type="submit" class="btn primary" id="email-change-submit">{gettext("Use this address")}</button>
            </form>
          <% "changed" -> %>
            <p id="email-change-done" role="status">{gettext("Your sign-in address was changed. Use it the next time you sign in.")}</p>
          <% "address_taken" -> %>
            <p id="email-change-taken" role="alert" style="color:#B91C1C">{gettext("This address belongs to another account by now. Nothing was changed.")}</p>
          <% "unavailable" -> %>
            <p id="email-change-unavailable" role="alert" style="color:#B91C1C">{gettext("That could not be done right now. Nothing was changed; open the link again.")}</p>
          <% _invalid -> %>
            <p id="email-change-invalid" role="alert" style="color:#B91C1C">{gettext("This link is invalid or has expired.")}</p>
        <% end %>
        <p style="margin-top:16px"><a href={Mount.label(@samen_mount, :login_path, "/login")} id="email-change-login">{gettext("Sign in")}</a></p>
      </div>
    </div>
    """
  end
end
