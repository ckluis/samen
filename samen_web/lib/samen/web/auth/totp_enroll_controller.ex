defmodule Samen.Web.Auth.TotpEnrollController do
  @moduledoc false
  # The three writes of the two-factor page (`Samen.Web.Auth.TotpEnrollLive`, ADR-035 §5 A7): enrolling (also again, with
  # another authenticator), new recovery codes, and turning two-factor off. They are plain POSTs, the same with and
  # without JavaScript, so a code or a password rides the body, never a URL and never the LiveView socket.
  #
  # Each asks for a confirmation first (`Samen.Web.Auth.Reauth`, in the transaction of the change): a current
  # authenticator or recovery code when two-factor is on, else the current password. The attempts are limited as a sign-in
  # is. A person with neither (they sign in through an identity provider) sets a password through the emailed reset link
  # before they turn two-factor on.
  #
  # `credential_id` is resolved from the authenticated SESSION here, NEVER from a client-controlled field (a hidden
  # credential id would let one user enroll 2FA on another's credential). Only the freshly-generated enrollment secret
  # rides the form (a hidden field): it is the user's own not-yet-persisted secret, confirmed by a live code.
  #
  # One-time recovery codes cannot ride a redirect URL, so they are handed back via the Phoenix FLASH (a signed,
  # single-use, same-user channel) and `TotpEnrollLive` renders them once on the `?enrolled=1` landing.
  #
  # Mounted by `Samen.Web.Router.samen_settings_routes/3` ONLY under the `spine_totp` opt.
  use Phoenix.Controller, formats: [:html]

  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify
  alias Samen.Web.Auth.Reauth
  alias Samen.Web.Auth.Totp
  alias Samen.Web.Auth.TotpPending
  alias Samen.Web.Mount

  @doc """
  `POST /settings/security/2fa`. Params: `totp_enroll[code]` (the live 6-digit code of the NEW authenticator),
  `totp_secret` (the hidden base32 secret shown on the page) and `confirmation`. On success the ONE atomic enroll
  (secret + recovery codes + `totp_enabled_at`), the `auth.totp_enrolled` audit + notice, and the recovery codes on the
  `?enrolled=1` landing.
  """
  def confirm(conn, params) do
    change(
      conn,
      params,
      fn mods, credential_id ->
        with {:ok, raw_secret} <- decode_secret(params["totp_secret"]),
             {:ok, _credential, codes} <- Totp.confirm_enrollment(mods, credential_id, raw_secret, extract_code(params)) do
          {:ok, codes}
        end
      end,
      fn conn, codes -> landing(conn, codes, "enrolled=1") end,
      {"totp_enrolled", fn -> gettext("Two-factor authentication was enabled on your account.") end}
    )
  end

  @doc """
  `POST /settings/security/2fa/recovery_codes`, with `confirmation`. Regenerates the caller's recovery codes (the old
  set stops working) and shows the new set once.
  """
  def regenerate(conn, params) do
    change(
      conn,
      params,
      fn mods, credential_id ->
        with {:ok, _credential, codes} <- Totp.regenerate_recovery_codes(mods, credential_id), do: {:ok, codes}
      end,
      fn conn, codes -> landing(conn, codes, "enrolled=1&regenerated=1") end,
      {"recovery_codes_regenerated", fn -> gettext("Your two-factor recovery codes were regenerated — the old codes no longer work.") end}
    )
  end

  @doc "`POST /settings/security/2fa/disable`, with `confirmation`. Turns 2FA off for the caller's credential."
  def disable(conn, params) do
    change(
      conn,
      params,
      &Totp.disable/2,
      fn conn, _credential -> redirect(conn, to: "#{enroll_path(conn)}?disabled=1") end,
      {"totp_disabled", fn -> gettext("Two-factor authentication was disabled on your account.") end}
    )
  end

  # -- private ----------------------------------------------------------------

  # The one way in: who asks, the confirmation, the change in the confirmation's transaction, then what follows it.
  defp change(conn, params, run, done, {event, body}) do
    mount = conn.private.samen_mount

    with {:ok, %{credential_id: credential_id}} <- Reauth.principal(conn, mount),
         mods = %{credential: Mount.resource(mount, Credential), user: Mount.resource(mount, User), repo: mount.repo},
         {:ok, result} <-
           Reauth.run(conn, mount, credential_id, params["confirmation"], "two_factor_change_failed", fn _credential ->
             run.(mods, credential_id)
           end) do
      if event != "recovery_codes_regenerated", do: TotpPending.drop(credential_id)
      Audit.auth_event(mount.repo, event: "auth.#{event}", subject_id: credential_id, actor_id: credential_id)
      Notify.notify_credential(Mount.resource(mount, User), credential_id, event, body)
      done.(conn, result)
    else
      {:error, reason} -> refuse(conn, reason)
      :error -> refuse(conn, :no_session)
    end
  end

  defp landing(conn, codes, query) do
    conn
    |> put_flash(:totp_recovery_codes, Enum.join(codes, "\n"))
    |> redirect(to: "#{enroll_path(conn)}?#{query}")
  end

  # `?error=1` is a code of the NEW authenticator that did not verify; the rest name the confirmation.
  @confirmation_codes %{
    wrong_code: "confirmation",
    wrong_password: "confirmation",
    no_password: "no_password",
    rate_limited: "rate_limited"
  }
  defp refuse(conn, reason), do: redirect(conn, to: "#{enroll_path(conn)}?error=#{Map.get(@confirmation_codes, reason, "1")}")

  defp decode_secret(b32) when is_binary(b32) do
    case Base.decode32(b32, padding: false) do
      {:ok, raw} -> {:ok, raw}
      _ -> {:error, :invalid_code}
    end
  end

  defp decode_secret(_), do: {:error, :invalid_code}

  defp extract_code(%{"totp_enroll" => %{"code" => code}}) when is_binary(code), do: code
  defp extract_code(_), do: ""

  defp enroll_path(conn), do: conn.private[:samen_totp_enroll_path] || "/settings/security/2fa"
end
