defmodule Samen.Web.Auth.TotpEnrollLive do
  @moduledoc """
  A7 — TOTP enrollment (ADR-035 §5 A7). Tenant-plane, self-service ("enroll
  MY OWN 2FA"): a fresh secret is generated on mount and shown as a
  QR code of its `otpauth://` URI (`Samen.Web.QrCode`, drawn here: the secret goes to no service), that URI and the plain secret (for manual entry), but is
  **never persisted** until the user proves possession by entering a valid
  code — `Samen.Web.Auth.Totp.confirm_enrollment/4` verifies the code against
  the FRESH secret and then, in ONE atomic write
  (`Samen.Identity.Totp.enroll/4`), sets the secret + a freshly-generated
  recovery-code set + `totp_enabled_at` together. There is no window where a
  secret exists on the row but 2FA isn't really live ("no half-enrolled
  lockouts").

  The page only reads. Its three forms (enroll, new recovery codes, turn off) are plain POSTs to
  `Samen.Web.Auth.TotpEnrollController`, the same with and without JavaScript, and each asks for a confirmation: a
  current authenticator or recovery code when two-factor is on, else the current password. The page has no events, so
  nothing on the LiveView socket changes a factor.

  ## B-SEC / S3 — `credential_id` is the AUTHENTICATED principal, never a param

  `credential_id` comes from `on_mount {Samen.Web.Auth, :ensure_authenticated}`
  (`socket.assigns.samen_credential_id`), which `samen_settings_routes/3` now
  attaches via a DEDICATED `live_session` for this route.

  It used to read `params["credential_id"]` FIRST, and the `live_session` this
  route rode carried NO `on_mount` at all — so the session fallback was never
  populated and the param was the only source. Combined with
  `SecurityLive.credential_id_for/2` handing the id out, that was an
  UNAUTHENTICATED 2FA strip / secret re-enroll / recovery-code regeneration on
  ANY credential (the kernel writes are `authorize?: false` by design — the
  surface WAS the authorization). The param leg is now consulted only in the
  explicitly DISARMED dev posture, exactly like `?org=`/`?user=`, and a mount
  that resolves NO credential renders the honest "no credential" card instead of
  acting on a client-named one.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  alias Samen.Web.Auth.Reauth
  alias Samen.Web.Auth.Totp
  alias Samen.Web.Auth.TotpPending
  alias Samen.Web.Mount
  alias Samen.Web.QrCode

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session, account: false)
    {:ok, load(socket, params)}
  end

  @doc false
  def load(socket, params) do
    credential_id = credential_id(socket, params)
    mount = socket.assigns.samen_mount

    # What the account really is, never what the URL says.
    status = Reauth.status(mount, credential_id)
    enrolled? = match?({:ok, %{two_factor?: true}}, status)
    # the landing after an enrollment or new codes: the ONE-TIME codes (handed over via flash — never a URL)
    codes = if enrolled? and params["enrolled"] == "1", do: flash_recovery_codes(socket)
    # Stable for this enrolment attempt: the dead render, the connected render and every
    # reconnect must show the SAME secret the user may already have scanned.
    raw_secret = TotpPending.fetch_or_create(credential_id)

    assign(socket,
      credential_id: credential_id,
      asks: asks(status),
      raw_secret: raw_secret,
      provisioning_uri: Totp.provisioning_uri(raw_secret, enroll_label(credential_id), issuer(mount)),
      confirm_form: to_form(%{}, as: :totp_enroll),
      error: error(params["error"]),
      notice: if(not enrolled? and params["disabled"] == "1", do: gettext("Two-factor authentication is off.")),
      enrolled?: enrolled?,
      recovery_codes: codes
    )
  end

  defp asks({:ok, %{asks: asks}}), do: asks
  # no such account (a dev page): the POST decides, by its own session
  defp asks({:error, :not_found}), do: :password
  defp asks({:error, :unavailable}), do: :unavailable

  defp error(nil), do: nil
  defp error("confirmation"), do: gettext("That confirmation was not accepted, so nothing was changed. A code works once: wait for the next one.")
  defp error("no_password"), do: gettext("This account has no password yet, so nothing was changed.")
  defp error("rate_limited"), do: gettext("Too many attempts. Wait a minute and try again.")
  defp error(_code), do: gettext("That code didn't verify — try the current code from your app.")

  # One-time recovery codes handed over by `TotpEnrollController` via flash (a
  # signed, same-user, single-use channel — never a URL). Read defensively: a
  # directly-constructed test socket carries no `:flash` assign.
  # B-SEC / S3 — the AUTHENTICATED principal wins. `samen_credential_id` is assigned by
  # `on_mount {Samen.Web.Auth, :ensure_authenticated}` (the dedicated `live_session` this route
  # rides). The `?credential_id=` leg survives ONLY for direct/dev mounts in the explicitly
  # DISARMED posture — the SAME gate `Samen.Web.CurrentOrg` applies to `?org=` — so on an armed
  # host a client can never name whose 2FA this page acts on.
  defp credential_id(socket, params) do
    socket.assigns[:samen_credential_id] ||
      if Samen.Web.CurrentOrg.param_trust_disarmed?(socket.assigns[:samen_mount]) do
        params["credential_id"]
      end
  end

  defp flash_recovery_codes(socket) do
    with %{} = flash <- socket.assigns[:flash],
         joined when is_binary(joined) and joined != "" <- Phoenix.Flash.get(flash, :totp_recovery_codes) do
      String.split(joined, "\n")
    else
      _ -> nil
    end
  end

  # T110 — the real `<form action=>` for the no-JS enroll POST, built off the
  # settings mount path (host-overridable) so it matches the paired POST route.
  defp enroll_action(%Mount{} = mount), do: "#{Mount.label(mount, :settings_path, "/settings")}/security/2fa"

  # text: the name of the account in the authenticator app
  defp enroll_label(nil), do: "Samen"
  # text: the name of the account in the authenticator app
  defp enroll_label(credential_id), do: "Samen:#{credential_id}"

  # text: a name
  defp issuer(%Mount{} = mount), do: Mount.label(mount, :totp_issuer, "Samen")

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="auth-totp-enroll" class="wrap" style="max-width:480px;margin:60px auto">
      <div class="card" style="padding:28px 24px">
        <h2 style="margin:0 0 4px">{gettext("Two-factor authentication")}</h2>

        <p :if={@error} id="totp-enroll-error" role="alert" style="color:#B91C1C;margin:8px 0">{@error}</p>
        <p :if={@notice} id="totp-notice" role="status" style="margin:8px 0">{@notice}</p>

        <div :if={@enrolled?} id="totp-enroll-done">
          <p id="totp-enroll-success">{gettext("Two-factor authentication is enabled.")}</p>

          <div :if={@recovery_codes} id="totp-recovery-codes">
            <p style="color:var(--muted)">
              {gettext("Save these recovery codes somewhere safe — each works ONCE, and this is the only time they're shown.")}
            </p>
            <ul>
              <li :for={{code, i} <- Enum.with_index(@recovery_codes)} id={"recovery-code-#{i}"} style="font-family:monospace">
                {code}
              </li>
            </ul>
          </div>

          <form id="totp-regenerate-form" action={"#{enroll_action(@samen_mount)}/recovery_codes"} method="post" style="margin-top:16px">
            <.confirmation id="totp-regenerate-confirmation" asks={@asks} />
            <button type="submit" id="totp-regenerate-codes" class="btn">{gettext("Regenerate recovery codes")}</button>
          </form>
          <form id="totp-disable-form" action={"#{enroll_action(@samen_mount)}/disable"} method="post" style="margin-top:16px">
            <.confirmation id="totp-disable-confirmation" asks={@asks} />
            <button type="submit" id="totp-disable" class="btn">{gettext("Disable two-factor authentication")}</button>
          </form>
        </div>

        <p :if={@asks == :nothing_to_ask} id="totp-enroll-no-password" style="color:var(--muted)">
          {gettext("You sign in through an identity provider and have no password here. To turn two-factor on, set a password first: ask for a reset link on the sign-in page.")}
        </p>
        <p :if={@asks == :unavailable} id="totp-enroll-unavailable" role="alert">
          {gettext("Your account could not be read right now. Reload the page to try again.")}
        </p>

        <div :if={@asks in [:password, :code] and is_nil(@recovery_codes)} id="totp-enroll-setup">
          <h3 :if={@enrolled?} style="margin:24px 0 4px">{gettext("Use another authenticator")}</h3>
          <p style="color:var(--muted)">
            {gettext("Scan this in your authenticator app, or enter the secret manually.")}
          </p>
          <.qr_code uri={@provisioning_uri} />
          <p id="totp-enroll-uri" style="word-break:break-all;font-family:monospace;font-size:12px">
            {@provisioning_uri}
          </p>
          <p id="totp-enroll-secret" style="font-family:monospace">{@raw_secret |> Base.encode32(padding: false)}</p>

          <.simple_form for={@confirm_form} id="totp-enroll-confirm-form" action={enroll_action(@samen_mount)} method="post">
            <input type="hidden" name="totp_secret" value={Base.encode32(@raw_secret, padding: false)} />
            <.form_field field={@confirm_form[:code]} label={gettext("Enter the code this secret shows now")} type="text" required />
            <.confirmation id="totp-enroll-confirmation" asks={@asks} />
            <:actions>
              <.button type="submit" variant="primary" id="totp-enroll-confirm">{gettext("Confirm and enable")}</.button>
            </:actions>
          </.simple_form>
        </div>
      </div>
    </div>
    """
  end

  attr(:uri, :string, required: true)

  # Dark on light in both themes, with the quiet zone a reader needs. An address too long for a code has the text below alone.
  defp qr_code(assigns) do
    assigns = assign(assigns, :code, with({:ok, rows} <- QrCode.rows(assigns.uri), do: QrCode.path(rows)))

    ~H"""
    <svg :if={not match?({:error, _}, @code)} id="totp-enroll-qr" role="img" aria-label={gettext("QR code for your authenticator app")} viewBox={"0 0 #{elem(@code, 1)} #{elem(@code, 1)}"} shape-rendering="crispEdges" style="display:block;width:220px;max-width:100%;margin:12px 0;border-radius:8px">
      <rect width="100%" height="100%" fill="#fff" />
      <path d={elem(@code, 0)} fill="#000" />
    </svg>
    """
  end

  attr(:id, :string, required: true)
  attr(:asks, :atom, required: true)

  # What the person is asked for before a change, and the CSRF token of the form it stands in.
  defp confirmation(assigns) do
    ~H"""
    <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
    <div class="field">
      <label for={@id}>{if @asks == :code, do: gettext("Current authenticator code, or a recovery code"), else: gettext("Current password")}</label>
      <input
        type={if @asks == :code, do: "text", else: "password"}
        id={@id}
        name="confirmation"
        autocomplete={if @asks == :code, do: "one-time-code", else: "current-password"}
        required
      />
    </div>
    """
  end
end
