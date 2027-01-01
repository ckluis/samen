defmodule Samen.Web.Auth.LoginLive do
  @moduledoc """
  A4 — full sign-in (ADR-035 §5 A4). Mounted at `GET /login` by
  `Samen.Web.Router.samen_auth_routes/1`. **Pre-actor public** (ADR-035 §6):
  no org data rendered.

  This page NEVER authenticates. The form is a plain `POST` to
  `Samen.Web.Auth.SessionController.create/2` (a real `action` + `method="post"`,
  no `phx-submit`), which is the ONE place a password is checked: it applies the
  T103 rate limits, mints the `Identity.Session` row, writes the cookies on that
  real HTTP response, and redirects back here with `?error=<code>` on a bad
  credential or an over-limit caller. A LiveView `handle_event` that ran
  `SignIn.authenticate/3` ahead of the POST would be an unthrottled
  password-guessing oracle over the websocket (it reveals ok/error), so there is
  none; the JS-on and JS-off paths are the same request.

  The page a person asked for before signing in comes as `return_to` (`Samen.Web.ReturnPath.login/2`) and goes along with the form
  and with each provider's link; only a same-site path is carried.

  Below the form are the ways on for a person who cannot fill it in: a link per identity provider the host mounted
  (`oidc:`) and configured, "Forgot your password?" and "Create an account". Sign-up and reset both need mail, so a
  deployment that declared it sends none (`Samen.Delivery.MailDeclaredNone`) shows who sets accounts instead.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  alias Samen.Delivery.MailDeclaredNone
  alias Samen.Web.Auth.Oidc
  alias Samen.Web.Mount
  alias Samen.Web.ReturnPath

  @impl true
  def mount(_params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    {:ok, load(socket)}
  end

  @doc false
  def load(socket) do
    assign(socket, form: blank_form(), error: nil, return_to: nil, mail_none?: MailDeclaredNone.declared?())
  end

  @impl true
  def handle_params(params, _uri, socket) do
    error = if code = params["error"], do: error_copy(code), else: socket.assigns[:error]
    {:noreply, assign(socket, error: error, return_to: ReturnPath.kept(params["return_to"]))}
  end

  # The controller redirects with `?error=rate_limited` for an over-limit caller and
  # `?error=1` for a bad credential (one generic message — no account-existence oracle).
  defp error_copy("rate_limited"), do: gettext("Too many sign-in attempts. Please wait a minute and try again.")
  defp error_copy("oidc_unconfirmed"),
    do: gettext("Confirm your email address first: sign in with your password and enter the code we send you.")

  defp error_copy("email_unverified"),
    do: gettext("Your identity provider did not confirm your email address. Sign up with a password, or ask your administrator.")

  defp error_copy("oidc_not_configured"),
    do: gettext("This way to sign in is not set up here. Use your email and password, or ask your administrator.")

  defp error_copy("oidc_failed"), do: gettext("Signing in through your identity provider did not work. Please try again.")

  defp error_copy(_), do: gettext("Invalid email or password.")

  defp blank_form, do: to_form(%{}, as: :login)

  defp login_action(%Mount{} = mount), do: Mount.label(mount, :login_path, "/login")
  defp reset_path(%Mount{} = mount), do: Mount.label(mount, :reset_path, "/reset")
  defp signup_path(%Mount{} = mount), do: Mount.label(mount, :signup_path, "/signup")

  # `{name, path}` of each mounted provider that has its credentials: a provider without them would be a dead button.
  defp providers(%Mount{} = mount) do
    for {provider, path} <- mount |> Mount.label(:oidc_providers, %{}) |> Enum.sort(), Oidc.configured?(provider), do: {provider_name(provider), path}
  end

  defp provider_name(provider), do: provider |> String.split("_") |> Enum.map_join(" ", &String.capitalize/1)

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="auth-login" class="wrap" style="max-width:420px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("Sign in")}</h2>

        <p :if={@error} id="login-error" style="color:#B91C1C;margin:8px 0">{@error}</p>

        <.simple_form
          for={@form}
          id="login-form"
          action={login_action(@samen_mount)}
          method="post"
        >
          <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
          <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />

          <.form_field field={@form[:email]} label={gettext("Email")} type="email" required />
          <.form_field field={@form[:password]} label={gettext("Password")} type="password" required />

          <div class="field" style="display:flex;align-items:center;gap:8px;margin-bottom:10px">
            <input type="checkbox" id="login-remember-me" name="login[remember_me]" value="true" />
            <label for="login-remember-me" style="font-size:13px">{gettext("Remember me for 60 days")}</label>
          </div>

          <:actions>
            <.button type="submit" variant="primary" id="login-submit">{gettext("Sign in")}</.button>
          </:actions>
        </.simple_form>

        <p :for={{name, path} <- providers(@samen_mount)} class="login-provider" style="margin:14px 0 0">
          <a class="btn" href={ReturnPath.with_return(path, @return_to)}>{gettext("Continue with %{provider}", provider: name)}</a>
        </p>

        <p :if={not @mail_none?} id="login-links" style="margin:18px 0 0;display:flex;justify-content:space-between;gap:12px;flex-wrap:wrap;font-size:13px">
          <a href={reset_path(@samen_mount)} id="login-forgot">{gettext("Forgot your password?")}</a>
          <a href={signup_path(@samen_mount)} id="login-signup">{gettext("Create an account")}</a>
        </p>
        <p :if={@mail_none?} id="login-mail-none" style="margin:18px 0 0;font-size:13px;color:var(--muted)">{MailDeclaredNone.notice()}</p>
      </div>
    </div>
    """
  end
end
