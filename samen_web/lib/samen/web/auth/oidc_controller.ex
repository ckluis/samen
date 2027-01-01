defmodule Samen.Web.Auth.OidcController do
  @moduledoc """
  A6 — the OIDC request + callback endpoints (ADR-035 §5 A6). Mounted ONLY when a
  host passes `oidc:` to `Samen.Web.Router.samen_auth_routes/1`; an app that does
  not enable OIDC has none of these routes (the module-absent contract).

  A plain Phoenix controller (not a LiveView) because the whole flow is
  cookie/session writes on real HTTP responses — the stashed `state`/`nonce` on
  the request leg, the minted `Identity.Session` token on the callback leg (the
  SAME reason `Samen.Web.Auth.SessionController` is a controller).

    * `GET /auth/oidc/:provider`          → `request/2` — redirect to the IdP,
      stashing `state`/`nonce` in the signed session. Unconfigured provider →
      fail-honest (redirect to login with `?error=oidc_not_configured`, never a
      fabricated redirect).
    * `GET /auth/oidc/:provider/callback` → `callback/2` — validate `state`,
      exchange the code (via `Samen.Web.Auth.Oidc`), then
      `Samen.Identity.OidcLink.link_or_provision/3` resolves/links/provisions the
      Credential and `Samen.Auth.SessionCreate` mints the session.

  `private:` carries the host `%Samen.Web.Mount{}` (built once at router-compile
  time) + the OIDC provider config, so this controller never hardcodes a host
  module (the `SessionController` precedent).
  """
  use Phoenix.Controller, formats: [:html]

  use Gettext, backend: Samen.Web.Gettext

  import Plug.Conn

  alias Samen.Auth.DeviceLabel
  alias Samen.Auth.SessionCreate
  alias Samen.Identity.OidcLink
  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify
  alias Samen.Web.Auth
  alias Samen.Web.Auth.Oidc
  alias Samen.Web.Auth.TotpStepUp
  alias Samen.Web.Mount
  alias Samen.Web.ReturnPath

  @session_params_key "samen_oidc_session_params"
  @return_key "samen_oidc_return_to"
  @default_return "/"

  @doc "`GET /auth/oidc/:provider` — redirect to the IdP (fail-honest if unconfigured)."
  def request(conn, %{"provider" => provider} = params) do
    config = oidc_config(conn)

    case Oidc.authorize_url(provider, config) do
      {:ok, url, session_params} ->
        conn
        |> put_session(@session_params_key, stringify(session_params))
        |> put_session(@return_key, ReturnPath.kept(params["return_to"]))
        |> redirect(external: url)

      {:error, _reason} ->
        back_to_login(conn, "oidc_not_configured")
    end
  end

  @doc """
  `GET /auth/oidc/:provider/callback` — validate `state`, link/provision the
  credential, then EITHER mint the session (no 2FA) OR detour through `/2fa`.

  ADR-035 §5 A6+A7 (T100): 2FA is an ACCOUNT property, not a password-flow
  property. If the resolved credential has `totp_enabled_at` set, the federated
  leg mints **no** `Identity.Session` — it arms the SAME `:totp_pending`
  interstitial the password path uses (`Samen.Web.Auth.TotpStepUp.challenge/4`)
  and redirects to `/2fa`, where `SessionController.verify_totp/2` verifies the
  second factor and performs the sole session mint via `finish_login`. An
  attacker who compromised the linked IdP account but lacks the TOTP code gets a
  pending token that authenticates nobody (it resolves against `AuthToken`, not
  `Session`), never a usable/elevatable session.
  """
  def callback(conn, %{"provider" => provider} = params) do
    config = oidc_config(conn)
    session_params = get_session(conn, @session_params_key) || %{}

    with {:ok, claims} <- Oidc.handle_callback(provider, params, session_params, config),
         {:ok, result} <-
           OidcLink.link_or_provision(claims, oidc_link_mods(conn),
             signup: provider_flag(conn, provider, :signup),
             trust_email: provider_flag(conn, provider, :trust_email)
           ) do
      audit_link(conn, result)

      conn
      |> delete_session(@session_params_key)
      |> start_for_identity(claims, result)
    else
      {:error, reason} ->
        back_to_login(conn, error_code(reason))
    end
  end

  @doc false
  # Start the sign-in of an identity the link step resolved. The identity row is read again with a share lock inside
  # the transaction that starts the session (or arms the second-factor step), so an identity retired in between has no
  # session started for it.
  def start_for_identity(conn, claims, %{credential_id: credential_id}) do
    mods = oidc_link_mods(conn)

    case OidcLink.with_live_identity(mods, claims.provider, claims.provider_uid, fn ->
           finish_or_step_up(conn, credential_id)
         end) do
      {:ok, conn} -> conn
      {:error, _reason} -> back_to_login(conn, "oidc_failed")
    end
  end

  # -- private -----------------------------------------------------------------

  # ADR-035 §5 A6+A7 (T100) — the account-property fork. A credential with
  # `totp_enabled_at` set NEVER mints a Session on the federated leg: it detours
  # through the shared `:totp_pending` → `/2fa` step-up. A non-TOTP credential
  # mints immediately (the pre-T100 path, unchanged control).
  defp finish_or_step_up(conn, credential_id) do
    mount = conn.private.samen_mount

    case TotpStepUp.sign_in_state(Mount.resource(mount, Credential), credential_id) do
      %{enrolled?: true, confirmation_required?: false, basis: basis} -> step_up(conn, mount, credential_id, basis)
      %{enrolled?: true} -> unconfirmed(conn)
      _ -> finish_login(conn, credential_id)
    end
  end

  defp unconfirmed(conn), do: back_to_login(conn, "oidc_unconfirmed")

  # The sign-in page with what went wrong; the page that was asked for stays with it.
  defp back_to_login(conn, error), do: redirect(conn, to: ReturnPath.with_return("#{login_path(conn)}?error=#{error}", get_session(conn, @return_key)))

  # The page asked for before the sign-in began, which `request/2` kept in the session.
  defp return_to(conn), do: conn |> get_session(@return_key) |> ReturnPath.safe(@default_return)

  defp step_up(conn, mount, credential_id, basis) do
    case TotpStepUp.challenge(conn, mount, credential_id, return_to: return_to(conn), proved: basis) do
      {:ok, conn} -> redirect(conn, to: totp_path(conn))
      {:error, _reason} -> back_to_login(conn, "oidc_failed")
    end
  end

  # The no-2FA path: mint the real `Identity.Session` and write the session
  # token on the HTTP response (unchanged from the pre-T100 direct mint).
  defp finish_login(conn, credential_id) do
    # The structural rule, as for the password sign-in: an account with a password whose address is not confirmed
    # (`Samen.Identity.Confirm.required?/1`) starts no session here either; it confirms through the code page.
    case TotpStepUp.sign_in_state(Mount.resource(conn.private.samen_mount, Credential), credential_id) do
      %{confirmation_required?: true} -> unconfirmed(conn)
      _ -> start_session(conn, credential_id)
    end
  end

  defp start_session(conn, credential_id) do
    case SessionCreate.create(session_create_mods(conn), credential_id, device_label: device_label(conn)) do
      {:ok, _session, raw_token} ->
        conn
        |> Auth.start_signed_in_session(raw_token)
        |> Samen.Web.SignedInEvent.signed_in(conn.private.samen_mount)
        |> delete_session(@return_key)
        |> redirect(to: return_to(conn))

      {:error, reason} ->
        back_to_login(conn, error_code(reason))
    end
  end

  defp audit_link(conn, %{status: status, credential_id: credential_id})
       when status in [:linked, :provisioned] do
    mount = conn.private.samen_mount

    # T09 addendum: the T06-era call omitted subject_id/actor_id (a nil-subject
    # aud_event row is unfindable via Samen.AuditEvent.for_subject/2, the
    # standard lookup every OTHER A10 audit call in this codebase supports) —
    # filled in here, additively, alongside the notify half below. No existing
    # test asserted on the prior (subject-less) shape.
    Audit.auth_event(mount.repo,
      event: "auth.sso_linked",
      subject_id: credential_id,
      actor_id: credential_id,
      detail: to_string(status)
    )

    notify_link(mount, credential_id)
  end

  defp audit_link(_conn, _result), do: :ok

  # ADR-035 §5 A10 (T09) — `auth.sso_linked`'s notify half (security notice),
  # co-located with the existing audit call above (the `TotpEnrollLive.fan_out/4`
  # precedent). Best-effort (`Notify.notify_credential/4` never raises); the
  # provider/uid never appear in the body (token-blind — INV-1).
  defp notify_link(mount, credential_id) do
    Notify.notify_credential(
      Mount.resource(mount, User),
      credential_id,
      "sso_linked",
      fn -> gettext("A new sign-in method was linked to your account.") end
    )
  end

  defp oidc_config(conn), do: conn.private[:samen_oidc_config]

  # A boolean provider option (`signup:`, `trust_email:`), read where the provider config is read (`Oidc`).
  defp provider_flag(conn, provider, option), do: Oidc.provider_option(oidc_config(conn), provider, option)

  defp oidc_link_mods(conn) do
    mount = conn.private.samen_mount

    %{
      org: Mount.resource(mount, Org),
      credential: Mount.resource(mount, Credential),
      user: Mount.resource(mount, User),
      membership: Mount.resource(mount, Membership),
      user_identity: Mount.resource(mount, UserIdentity),
      session: Mount.resource(mount, Session),
      auth_token: Mount.resource(mount, AuthToken),
      # the sockets of the sessions a proof revokes are closed once it has committed (a host may set
      # `private: %{samen_on_sessions_revoked: fun}` to take the digests itself)
      on_sessions_revoked: conn.private[:samen_on_sessions_revoked] || (&Samen.Web.Auth.SessionSockets.disconnect(conn, &1)),
      repo: mount.repo
    }
  end

  defp session_create_mods(conn) do
    mount = conn.private.samen_mount

    %{
      session: Mount.resource(mount, Session),
      org: Mount.resource(mount, Org),
      membership: Mount.resource(mount, Membership),
      user: Mount.resource(mount, User),
      credential: Mount.resource(mount, Credential),
      repo: mount.repo
    }
  end

  defp device_label(conn) do
    conn
    |> get_req_header("user-agent")
    |> List.first()
    |> DeviceLabel.from_user_agent()
  end

  defp login_path(conn), do: conn.private[:samen_login_path] || "/login"

  defp totp_path(conn), do: conn.private[:samen_totp_path] || "/2fa"

  # A bounded error code for the login redirect — never leaks WHY beyond a coarse
  # class (no account-existence oracle; `:no_account` and a strategy failure both
  # land the user on login with a generic marker).
  defp error_code(:invalid_state), do: "oidc_state"
  defp error_code(:not_configured), do: "oidc_not_configured"
  defp error_code(:no_account), do: "oidc_no_account"
  # The IdP did not confirm the email: nothing was linked or provisioned, and the login page says so.
  defp error_code(:email_unverified), do: "email_unverified"
  # The IdP email names an existing account whose address is not confirmed yet: nothing was linked, no session.
  defp error_code(:email_unconfirmed), do: "oidc_unconfirmed"
  defp error_code(_), do: "oidc_failed"

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other
end
