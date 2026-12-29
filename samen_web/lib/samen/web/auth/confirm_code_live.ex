defmodule Samen.Web.Auth.ConfirmCodeLive do
  @moduledoc false
  # Confirm the email by a six-digit code, right after sign-up and before the first sign-in. Mounted at
  # `GET /verify/code` by `Samen.Web.Router.samen_auth_routes/1`. **Pre-actor public** (ADR-035 §6): it renders no org
  # data, only the address the person typed in THIS session.
  #
  # The page is about the account the confirm-code marker in the session names (`Samen.Web.Auth.ConfirmCode`); without
  # a live marker it redirects to the sign-in page. It never reads a credential, the vault or the database: the address
  # it shows is the one in the marker, and everything else is fixed copy plus a NON-secret status flag in the query
  # string (`?error=wrong`, `?error=capped`, `?sent=1`, `?throttled=1`). The page is therefore the same for every
  # marker, whatever account it names or whether it names one at all.
  #
  # Both forms are plain `method="post"` forms with a CSRF token and work without JavaScript:
  #
  #   * `POST /verify/code` → `Samen.Web.Auth.SessionController.verify_code/2` (a right code signs the person in through
  #     the same continuation a right password takes);
  #   * `POST /verify/code/resend` → `Samen.Web.Auth.AccountController.resend_code/2` ("Send a new code").
  #
  # "Use a different email" goes back to the sign-up page.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  alias Samen.Delivery.MailDeclaredNone
  alias Samen.Web.Auth.ConfirmCode
  alias Samen.Web.Mount

  @impl true
  def mount(_params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)

    mount = socket.assigns.samen_mount

    case ConfirmCode.fetch(session) do
      {:ok, marker} ->
        if pending?(mount, marker) do
          {:ok, assign(socket, email: marker.email, notice: nil, error: nil)}
        else
          {:ok, redirect(socket, to: Mount.label(mount, :login_path, "/login"))}
        end

      :none ->
        {:ok, redirect(socket, to: Mount.label(mount, :login_path, "/login"))}
    end
  end

  # A marker that names a credential whose address is already confirmed has nothing left to confirm here: the person
  # signs in. A marker that names no credential (a decoy) keeps the page, and so does one whose password changed while
  # the address is still unconfirmed (it answers like any other marker).
  defp pending?(mount, marker) do
    case Samen.Web.Auth.TotpStepUp.sign_in_state(Mount.resource(mount, Credential), marker.cid) do
      nil -> true
      %{confirmation_required?: required?} -> required?
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_status(socket, params)}
  end

  defp apply_status(socket, %{"error" => "capped"}),
    do: assign(socket, notice: nil, error: gettext("Too many tries. Use the link in the mail we sent you, or ask for a new code."))

  defp apply_status(socket, %{"error" => _}),
    do: assign(socket, notice: nil, error: gettext("That code is not right. Check the latest mail, or send a new code."))

  defp apply_status(socket, %{"sent" => "1"}),
    do: assign(socket, error: nil, notice: gettext("If that address can be confirmed, a new code is on its way."))

  defp apply_status(socket, %{"throttled" => "1"}),
    do:
      assign(socket,
        error: nil,
        notice: gettext("Too many requests for that address. Use the code in the latest mail, or wait a few minutes.")
      )

  defp apply_status(socket, _params), do: socket

  defp code_action(%Mount{} = mount), do: Mount.label(mount, :confirm_code_path, "/verify/code")
  defp resend_action(%Mount{} = mount), do: code_action(mount) <> "/resend"
  defp login_action(%Mount{} = mount), do: Mount.label(mount, :login_path, "/login")
  defp signup_action(%Mount{} = mount), do: Mount.label(mount, :signup_path, "/signup")

  @impl true
  def render(assigns) do
    ~H"""
    <div id="auth-confirm-code" class="wrap" style="max-width:420px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("Check your email")}</h2>
        <p id="confirm-code-sent-to" style="margin:0 0 18px;color:var(--muted)">
          <.sentence text={gettext("We sent a code to <email/>")}>
            <:tag name="email"><strong>{@email}</strong></:tag>
          </.sentence>
        </p>

        <p :if={@notice} id="confirm-code-notice" style="color:#15803D;margin:8px 0">{@notice}</p>
        <p :if={@error} id="confirm-code-error" style="color:#B91C1C;margin:8px 0">{@error}</p>

        <form id="confirm-code-form" action={code_action(@samen_mount)} method="post">
          <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
          <label for="confirm-code" style="display:block;margin-bottom:6px">{gettext("6-digit code")}</label>
          <input
            id="confirm-code"
            type="text"
            name="code[code]"
            inputmode="numeric"
            autocomplete="one-time-code"
            pattern="[0-9 ]*"
            maxlength="12"
            required
            autofocus
            style="width:100%;margin-bottom:10px"
          />
          <.button type="submit" variant="primary" id="confirm-code-submit">{gettext("Confirm")}</.button>
        </form>

        <form :if={not MailDeclaredNone.declared?()} id="confirm-code-resend-form" action={resend_action(@samen_mount)} method="post" style="margin-top:18px">
          <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
          <.button type="submit" id="confirm-code-resend">{gettext("Send a new code")}</.button>
        </form>

        <p style="margin:18px 0 0">
          <a id="confirm-code-different-email" href={signup_action(@samen_mount)}>{gettext("Use a different email")}</a>
          · <a id="confirm-code-sign-in" href={login_action(@samen_mount)}>{gettext("Sign in")}</a>
        </p>
      </div>
    </div>
    """
  end
end
