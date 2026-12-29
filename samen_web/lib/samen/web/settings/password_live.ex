defmodule Samen.Web.Settings.PasswordLive do
  @moduledoc false
  # The change-password page, `<settings>/security/password`, mounted by `samen_settings_routes` with
  # `spine_sessions: true` in a `live_session` that requires a signed-in person.
  #
  # It is one plain card with a `<form method="post">` to `Samen.Web.Settings.PasswordController`: no password crosses the
  # LiveView socket, and nothing typed is shown again. A person with two-factor on is asked for a code as well. A person
  # without a password (they sign in through an identity provider) gets the way to set one instead of the form.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Auth.PasswordPolicy
  alias Samen.Web.Auth.Reauth
  alias Samen.Web.Mount

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session, account: false)
    mount = socket.assigns.samen_mount

    status =
      if Samen.Web.Settings.Live.operator_plane?(mount),
        do: :operator_plane,
        else: Reauth.status(mount, socket.assigns[:samen_credential_id])

    code = Samen.Web.Outcome.code(socket, :password, nil, params)
    {:ok, assign(socket, status: status, notice: message(code), done?: code == "changed")}
  end

  @doc "The page's path for `mount`."
  @spec path(Mount.t()) :: String.t()
  def path(%Mount{} = mount), do: "#{Mount.label(mount, :settings_path, "/settings")}/security/password"

  defp messages, do: %{
    "changed" => gettext("Your password was changed. Every other session was signed out."),
    "mismatch" => gettext("The two new passwords are not the same. Nothing was changed."),
    "wrong_password" => gettext("The current password is not right. Nothing was changed."),
    "weak_password" => gettext("The new password needs at least %{min_length} characters. Nothing was changed.", min_length: PasswordPolicy.min_length()),
    "same_password" => gettext("The new password is the current one. Nothing was changed."),
    "wrong_code" => gettext("That code was not accepted. Each code works once: wait for the next one. Nothing was changed."),
    "no_password" => gettext("This account has no password yet. Nothing was changed."),
    "rate_limited" => gettext("Too many attempts. Wait a minute and try again."),
    "operator_plane" => gettext("A password is changed by its owner, on their own settings page."),
    "unavailable" => gettext("That could not be done right now. Nothing was changed; try again.")
  }

  @doc "The words for a `status` code of `Samen.Web.Settings.PasswordController`; `nil` for anything else."
  @spec message(term()) :: String.t() | nil
  def message(code) when is_binary(code), do: Map.get(messages(), code)
  def message(_code), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <div id="settings-password" class="wrap" style="max-width:480px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("Change password")}</h2>

        <p :if={@notice} id="password-notice" role="status" style={"margin:8px 0;color:" <> if(@done?, do: "#26307a", else: "#B91C1C")}>
          {@notice}
        </p>

        <%= case @status do %>
          <% {:ok, %{asks: :nothing_to_ask}} -> %>
            <p id="password-provider-only" style="color:var(--muted)">
              {gettext("You sign in through an identity provider, so there is no password to change. To set one, ask for a reset link on the sign-in page: it is sent to your address.")}
            </p>
          <% {:ok, %{two_factor?: two_factor?}} -> %>
            <p style="color:var(--muted)">{gettext("Your other sessions are signed out. This one stays.")}</p>
            <form id="password-form" method="post" action={path(@samen_mount)}>
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(path(@samen_mount))} />
              <.password_field name="current" label={gettext("Current password")} autocomplete="current-password" />
              <.password_field name="new" label={gettext("New password (at least %{min_length} characters)", min_length: PasswordPolicy.min_length())} autocomplete="new-password" />
              <.password_field name="again" label={gettext("New password again")} autocomplete="new-password" />
              <div :if={two_factor?} class="field">
                <label for="password-code">{gettext("Authenticator or recovery code")}</label>
                <input type="text" id="password-code" name="password[code]" autocomplete="one-time-code" required />
              </div>
              <button type="submit" class="btn primary" id="password-submit" style="margin-top:12px">{gettext("Change password")}</button>
            </form>
          <% :operator_plane -> %>
            <p id="password-operator-note" style="color:var(--muted)">{message("operator_plane")}</p>
          <% _unreadable -> %>
            <p id="password-unavailable" role="alert">{gettext("Your account could not be read right now. Reload the page to try again.")}</p>
        <% end %>

        <p style="margin-top:16px"><a href={String.replace_suffix(path(@samen_mount), "/password", "")} id="password-back">{gettext("Back to security")}</a></p>
      </div>
    </div>
    """
  end

  attr(:name, :string, required: true)
  attr(:label, :string, required: true)
  attr(:autocomplete, :string, required: true)

  defp password_field(assigns) do
    ~H"""
    <div class="field">
      <label for={"password-#{@name}"}>{@label}</label>
      <input type="password" id={"password-#{@name}"} name={"password[#{@name}]"} autocomplete={@autocomplete} required />
    </div>
    """
  end
end
