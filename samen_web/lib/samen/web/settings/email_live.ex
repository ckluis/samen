defmodule Samen.Web.Settings.EmailLive do
  @moduledoc false
  # The page where a person changes the address they sign in with, `<settings>/security/email`, mounted by `samen_settings_routes` with
  # `spine_sessions: true` in a `live_session` that requires a signed-in person.
  #
  # One plain card with a `<form method="post">` to `Samen.Web.Settings.EmailController`. Neither address is shown: the page names no
  # address at all, so there is nothing on it to mask.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Web.Auth.Reauth
  alias Samen.Web.Mount

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session, account: false)
    mount = socket.assigns.samen_mount

    status = if Samen.Web.Settings.Live.operator_plane?(mount), do: :operator_plane, else: Reauth.status(mount, socket.assigns[:samen_credential_id])
    code = Samen.Web.Outcome.code(socket, :email, nil, params)
    {:ok, assign(socket, status: status, notice: message(code), done?: code == "sent")}
  end

  @doc "The page's path for `mount`."
  @spec path(Mount.t()) :: String.t()
  def path(%Mount{} = mount), do: "#{Mount.label(mount, :settings_path, "/settings")}/security/email"

  @doc "The words for a `status` code of `Samen.Web.Settings.EmailController`; `nil` for anything else."
  @spec message(term()) :: String.t() | nil
  def message("sent"), do: gettext("We sent a link to the new address. Open it within 24 hours to finish. Until then you sign in with your current address.")
  def message("invalid_address"), do: gettext("That is not an email address. Nothing was changed.")
  def message("same_address"), do: gettext("You already sign in with that address. Nothing was changed.")
  def message("wrong_password"), do: gettext("The current password is not right. Nothing was changed.")
  def message("wrong_code"), do: gettext("That code was not accepted. Each code works once: wait for the next one. Nothing was changed.")
  def message("no_password"), do: gettext("This account has no password yet. Set one first. Nothing was changed.")
  def message("no_mail"), do: gettext("This app sends no mail, so an address cannot be confirmed. Nothing was changed.")
  def message("rate_limited"), do: gettext("Too many attempts. Wait a while and try again.")
  def message("operator_plane"), do: gettext("A sign-in address is changed by its owner, on their own settings page.")
  def message("unavailable"), do: gettext("That could not be done right now. Nothing was changed; try again.")
  def message(_code), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <div id="settings-email" class="wrap" style="max-width:480px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("Change sign-in address")}</h2>

        <p :if={@notice} id="email-notice" role="status" style={"margin:8px 0;color:" <> if(@done?, do: "#26307a", else: "#B91C1C")}>
          {@notice}
        </p>

        <%= case @status do %>
          <% {:ok, %{asks: :nothing_to_ask}} -> %>
            <p id="email-provider-only" style="color:var(--muted)">
              {gettext("You sign in through an identity provider and have no password yet. To change the address here, first set a password: ask for a reset link on the sign-in page.")}
            </p>
          <% {:ok, %{asks: asks}} -> %>
            <p style="color:var(--muted)">
              {gettext("The new address gets a link. Your address changes when you open it. Your current address gets a notice.")}
            </p>
            <form id="email-form" method="post" action={path(@samen_mount)}>
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(path(@samen_mount))} />
              <div class="field">
                <label for="email-new">{gettext("New address")}</label>
                <input type="email" id="email-new" name="email[new]" autocomplete="email" maxlength="254" required />
              </div>
              <Samen.Web.Settings.ProofField.proof_field form="email" asks={asks} />
              <button type="submit" class="btn primary" id="email-submit" style="margin-top:12px">{gettext("Send the link")}</button>
            </form>
          <% :operator_plane -> %>
            <p id="email-operator-note" style="color:var(--muted)">{message("operator_plane")}</p>
          <% _unreadable -> %>
            <p id="email-unavailable" role="alert">{gettext("Your account could not be read right now. Reload the page to try again.")}</p>
        <% end %>

        <p style="margin-top:16px"><a href={String.replace_suffix(path(@samen_mount), "/email", "")} id="email-back">{gettext("Back to security")}</a></p>
      </div>
    </div>
    """
  end
end
