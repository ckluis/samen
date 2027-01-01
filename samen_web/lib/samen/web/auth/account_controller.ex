defmodule Samen.Web.Auth.AccountController do
  @moduledoc """
  ADR-035 §5 A1/A3/A5 — the framework's PRE-ACTOR account-mutation endpoints,
  the no-JS HTTP fallbacks for the identity-spine LiveViews.

  Since ADR-042 the platform DOES ship a LiveView client (`Samen.Web.Layouts`),
  so with JS these forms are enhanced-in-place and the socket connects. But this
  auth/first-run/recovery spine is **Class A** (ADR-042 §5): its controller-POST
  fallback is a BINDING no-JS floor — with JavaScript disabled or broken a user
  MUST still be able to sign up, get in, and recover the account, so every
  `phx-submit` form here also carries a real HTML submit that POSTs to these
  actions. `Samen.Web.Auth.LoginLive` + `Samen.Web.Auth.SessionController`
  already solve this for A4 sign-in — the form carries a REAL `action` +
  `method="post"` so a no-JS browser POSTs it natively, and the controller
  re-runs the mutation server-side (never trusting a client-only check). This
  controller extends that SAME precedent to the pre-actor identity surfaces the
  `SessionController` pattern was never applied to:

    * `POST /signup`         → `register/2`      — `Samen.Identity.Register.register/2` (A1)
    * `POST /verify/:token`  → `confirm_email/2` — `Samen.Identity.Confirm.consume/2` (A2)
    * `POST /verify/resend`  → `resend_verification/2` — `Samen.Identity.Confirm.resend/2` (A2)
    * `POST /verify/code/resend` → `resend_code/2` — the same request, from the code page
    * `POST /reset`          → `request_reset/2`  — `Samen.Identity.Reset.request/2` (A3)
    * `POST /reset/:token`   → `reset/2`          — `Samen.Identity.Reset.consume/3` (A3)
    * `POST /invite/:token`  → `accept_invite/2`  — `Samen.Identity.Invite.accept/3` (A5)

  Mounted by `Samen.Web.Router.samen_auth_routes/1`; each route's `private:`
  carries the host's `%Samen.Web.Mount{}` (built once at router-compile time)
  plus the surface paths, so the controller never hardcodes a host module —
  the same per-host parameterization `SessionController` uses.

  ## Security invariant (T110) — no credential in a URL, ever

  Every credential/token BODY value (`registration[password]`, the new/reset
  password, the invite password) rides the POST **body**, never a query string.
  This controller only ever `redirect/2`s to a path plus NON-secret status
  flags (`?error=weak_password`, `?reset=1`, `?joined=1`),
  never echoing a password/token into the redirect target. Verify/reset/invite
  tokens that are PART of the URL path (`/reset/:token`, `/invite/:token`) are
  how the token *arrives* — legitimate, unchanged here.

  ## Rate limiting lives HERE (the real enforcement point)

  A no-JS POST hits this controller directly, bypassing the LiveView entirely,
  so the ADR-038 §6.3 brute-force limits (`:registration_ip`,
  `:token_request_account`) are enforced HERE — the authoritative site — not
  only in the LiveView's inline-validation `handle_event`. The LiveViews keep a
  cheap password-length pre-check purely for the JS-connected inline UX.

  ## No account-existence oracle (ADR-035 §5 A1/A3)

  Registration and reset-request return the SAME generic outcome whether or not
  the email already exists — `register/2` redirects to the code page for both
  a fresh signup AND a duplicate (`Register.register/2`'s `:registered` and
  `:duplicate` collapse to one `{:ok, _}` shape); `request_reset/2` always
  redirects to `?requested=1`. A weak password is the one non-oracle-leaking
  distinguishable rejection.
  """
  use Phoenix.Controller, formats: [:html]

  import Plug.Conn

  alias Samen.Delivery.AuthMailer
  alias Samen.Delivery.MailDeclaredNone
  alias Samen.Identity.Confirm
  alias Samen.Identity.Invite
  alias Samen.Identity.Register
  alias Samen.Identity.Reset
  alias Samen.Observability.Failure
  alias Samen.Web.Auth.ConfirmCode
  alias Samen.Web.Auth.ConfirmLive
  alias Samen.Web.Mount
  alias Samen.Web.RateLimit

  # -- A1 registration --------------------------------------------------------

  @doc """
  `POST /signup`. Params: `registration[org_name|first_name|last_name|email|password]`.
  Enforces the `:registration_ip` limit (5/hr per IP, ADR-038 §6.3) HERE — the
  no-JS path never runs the LiveView's guard — then the atomic A1 transaction.
  A new account, a duplicate address (confirmed or not) and any other accepted request redirect to the SAME place,
  the code page (`Samen.Web.Auth.ConfirmCodeLive`), with a pending marker in the session
  (`Samen.Web.Auth.ConfirmCode`): a real one only for the credential this very request created, a decoy of the same
  shape for every other address (no oracle). A weak password, an over-limit caller and a failed request redirect
  back to the signup page with a NON-secret status flag: `?error=weak_password`, `?error=rate_limited` or
  `?error=1`. The password never leaves the POST body.
  """
  def register(conn, %{"registration" => params}) do
    mount = conn.private.samen_mount
    path = signup_path(conn)

    # mail declared none: the administrator makes the accounts; this request creates and sends nothing
    if MailDeclaredNone.declared?(), do: redirect(conn, to: path), else: register_account(conn, mount, path, params)
  end

  def register(conn, _params), do: redirect(conn, to: "#{signup_path(conn)}?error=1")

  defp register_account(conn, mount, path, params) do
    case RateLimit.check(:registration_ip, :ip, remote_ip(conn)) do
      {:error, :rate_limited} ->
        redirect(conn, to: "#{path}?error=rate_limited")

      :ok ->
        attrs = %{
          org_name: trim(params["org_name"]),
          first_name: trim(params["first_name"]),
          last_name: trim(params["last_name"]),
          email: trim(params["email"]),
          password: params["password"] || ""
        }

        case Register.register(attrs, register_mods(mount)) do
          {:ok, %{status: :registered} = registered} ->
            # The code and the verify link go out in this request; the raw token and the code stay on this stack
            # and in the mail content.
            send_mail(:email_verify,
              credential_id: registered.credential.id,
              raw_token: registered.raw_verify_token,
              code: registered.raw_confirm_code,
              mods: register_mods(mount)
            )

            # This request created the credential: its marker is the one real kind.
            conn
            |> ConfirmCode.start(
              ConfirmCode.marker(registered.credential.id, attrs.email,
                fingerprint: Samen.Identity.Confirm.password_fingerprint(registered.credential.password_hash)
              )
            )
            |> redirect(to: ConfirmCode.code_path(conn))

          {:ok, %{status: :duplicate, credential_id: credential_id}} ->
            # The same answer, and the same kind of work (one mail dispatch): the address's owner is told an account
            # exists. No token is minted for it, and the marker is a decoy that names no credential.
            send_mail(:account_exists, [credential_id: credential_id, mods: register_mods(mount)], fn -> notice_allowed?(attrs.email) end)

            conn
            |> ConfirmCode.start(ConfirmCode.decoy(attrs.email))
            |> redirect(to: ConfirmCode.code_path(conn))

          {:error, :weak_password} ->
            redirect(conn, to: "#{path}?error=weak_password")

          {:error, _reason} ->
            redirect(conn, to: "#{path}?error=1")
        end
    end
  end

  # -- A2 confirm the address by the link of the mail ----------------------------

  @doc """
  `POST /verify/:token` - the button of `Samen.Web.Auth.ConfirmLive`, and the one place a link's token is consumed
  (`Samen.Identity.Confirm.consume/2`, single-use). Redirects back to the page with a non-secret flag; it signs nobody in.
  """
  def confirm_email(conn, %{"token" => token}) do
    mount = conn.private.samen_mount

    flag =
      case Confirm.consume(token, ConfirmLive.mods(mount, conn)) do
        # an account with no password has no way to sign in once its identities are gone: the page says so
        {:ok, %{password_hash: nil}} -> "verified=no_sign_in"
        {:ok, _} -> "verified=1"
        # a token that is not valid and any other refusal of the proof read alike: no crash page, no detail
        {:error, _reason} -> "error=invalid_token"
      end

    redirect(conn, to: "#{ConfirmLive.path(mount, token)}?#{flag}")
  end

  # -- A2 resend the verify link -----------------------------------------------

  @doc """
  `POST /verify/resend`. Params: `resend[email]`. Enforces the `:token_request_account` limit (3/15min per
  `email_bidx`) HERE, then `Confirm.resend/2`, which mints a new verify token for an unverified account and mails
  it (and makes the unused ones minted in an earlier second unusable). The answer is the SAME redirect to `?resent=1` for a known
  address, an unknown one and an already-verified one; the limited answer is `?throttled=1` for every address,
  because the limiter keys on the supplied address whether or not it has an account.
  """
  def resend_verification(conn, %{"resend" => %{"email" => email}}) when is_binary(email) do
    path = signup_path(conn)

    # mail declared none: no link can be mailed; this request mints and sends nothing
    if MailDeclaredNone.declared?(), do: redirect(conn, to: path), else: resend_link(conn, path, email)
  end

  def resend_verification(conn, _params), do: redirect(conn, to: "#{signup_path(conn)}?resent=1")

  defp resend_link(conn, path, email) do
    case ConfirmCode.request(conn.private.samen_mount, trim(email)) do
      :throttled -> redirect(conn, to: "#{path}?throttled=1")
      :sent -> redirect(conn, to: "#{path}?resent=1")
    end
  end

  @doc """
  `POST /verify/code/resend` — "Send a new code" on the code page. The address is the one in the pending marker
  (what the person typed in this session); without a live marker the answer is the sign-in page. The request is
  `ConfirmCode.request/2` (the `:token_request_account` limit, then `Confirm.resend/2`), and the answer is the same
  for a real marker and a decoy: back to the code page with `?sent=1`, or `?throttled=1`. A new code starts the
  marker's lifetime and its wrong-code wording again.
  """
  def resend_code(conn, _params) do
    conn = fetch_session(conn)

    case {MailDeclaredNone.declared?(), ConfirmCode.fetch(get_session(conn))} do
      {true, {:ok, _marker}} ->
        # mail declared none: no code can be mailed; this request mints and sends nothing
        redirect(conn, to: ConfirmCode.code_path(conn))

      {_, {:ok, marker}} ->
        flag =
          case ConfirmCode.request(conn.private.samen_mount, marker.email) do
            :throttled -> "throttled=1"
            :sent -> "sent=1"
          end

        conn
        |> ConfirmCode.put(ConfirmCode.refresh(marker))
        |> redirect(to: "#{ConfirmCode.code_path(conn)}?#{flag}")

      {_, :none} ->
        redirect(conn, to: conn.private[:samen_login_path] || "/login")
    end
  end

  # -- A3 password reset ------------------------------------------------------

  @doc """
  `POST /reset`. Params: `reset[email]`. Enforces the `:token_request_account`
  limit (3/15min per `email_bidx`) HERE, then mints+dispatches the reset token
  via `Reset.request/2`. ALWAYS redirects to `?requested=1` — the uniform
  no-oracle outcome whether or not the account exists (the email is never
  echoed to the URL). With the deployment declared mail-less
  (`config :samen_core, :mail_declared_none, true`) it mints and sends nothing
  and redirects to the plain reset page, which says so.
  """
  def request_reset(conn, %{"reset" => %{"email" => email}}) do
    path = reset_path(conn)
    mount = conn.private.samen_mount
    email = trim(email)

    # mail declared none: no reset mail can go out; this request creates and sends nothing
    if MailDeclaredNone.declared?(), do: redirect(conn, to: path), else: request_reset_mail(conn, mount, path, email)
  end

  def request_reset(conn, _params), do: redirect(conn, to: "#{reset_path(conn)}?requested=1")

  defp request_reset_mail(conn, mount, path, email) do
    case reset_rate_limit(email) do
      {:error, :rate_limited} ->
        # `?throttled=1` is NOT an account-existence oracle: the limiter keys on
        # the SUPPLIED `email_bidx` and fires identically whether or not that
        # email has an account (same posture as the uniform copy). It only tells
        # the caller "you've asked too often" — the SAME signal the pre-T110
        # LiveView already surfaced.
        redirect(conn, to: "#{path}?throttled=1")

      :ok ->
        # A failure of the request is reported by name and never changes the answer, like sign-up's and the resend's.
        case safely(fn -> Reset.request(email, reset_request_mods(mount)) end) do
          {:ok, :sent} -> :ok
          {:error, reason} -> Failure.report_write(:reset_mail_dispatch, nil, reason)
        end

        redirect(conn, to: "#{path}?requested=1")
    end
  end

  @doc """
  `POST /reset/:token`. Params: `reset[password]` (the NEW password, in the
  body) plus the reset `:token` in the URL path (how the link arrives — a path
  token, not a query-string credential). Runs the atomic A3 consume
  (`Reset.consume/3`: rehash, revoke every session, audit). Redirects to
  `/reset/:token` with a status flag: `?reset=1`, `?error=weak_password`,
  `?error=invalid_token`, or `?error=1`. The new password never leaves the body.
  """
  def reset(conn, %{"token" => token, "reset" => %{"password" => password}}) do
    mount = conn.private.samen_mount
    base = "#{reset_path(conn)}/#{token}"

    case Reset.consume(token, password, reset_mods(mount, conn)) do
      {:ok, _credential} ->
        redirect(conn, to: "#{base}?reset=1")

      {:error, :weak_password} ->
        redirect(conn, to: "#{base}?error=weak_password")

      {:error, :invalid_token} ->
        redirect(conn, to: "#{base}?error=invalid_token")

      {:error, _reason} ->
        redirect(conn, to: "#{base}?error=1")
    end
  end

  def reset(conn, %{"token" => token}), do: redirect(conn, to: "#{reset_path(conn)}/#{token}?error=1")

  # -- A5 invitation accept ---------------------------------------------------

  @doc """
  `POST /invite/:token`. Two forms. With `accept[password]` (the password form of an address with no account, or the
  NEW password of one whose account was never confirmed; in the body, with the invite `:token` in the URL path) it runs
  the atomic A5 accept (`Invite.accept/3`: the confirmed account and the membership, or the reset path's change and the
  membership). With no body (the Join button of an account whose address is confirmed) it runs the same accept with no
  password: it adds the membership and changes nothing else; a token whose case needs a password is `?error=weak_password`.
  Redirects to `/invite/:token` with a status flag: `?joined=1`,
  `?error=weak_password` (also the `:password_required` case — the form is
  re-shown), or `?error=<terminal>` for expired/revoked/already-accepted, or
  `?error=suspended` (a suspended member's token: nothing is reactivated). The token is the only input that decides
  who joins and what is proved: no parameter, header or `?org=` names an account or an organisation. The password never
  leaves the body.
  """
  def accept_invite(conn, %{"token" => token, "accept" => %{"password" => password}}) do
    mount = conn.private.samen_mount
    base = "#{invite_path(conn)}/#{token}"

    case Invite.accept(invite_mods(mount, conn), token, password: password) do
      {:ok, _joined} ->
        redirect(conn, to: "#{base}?joined=1")

      {:error, reason} when reason in [:weak_password, :password_required] ->
        redirect(conn, to: "#{base}?error=weak_password")

      {:error, reason} ->
        redirect(conn, to: "#{base}?error=#{invite_error_code(reason)}")
    end
  end

  # The Join button of an account whose address is confirmed: no password in the body.
  def accept_invite(conn, %{"token" => token}) do
    mount = conn.private.samen_mount
    base = "#{invite_path(conn)}/#{token}"

    case Invite.accept(invite_mods(mount, conn), token) do
      {:ok, _joined} -> redirect(conn, to: "#{base}?joined=1")
      {:error, :password_required} -> redirect(conn, to: "#{base}?error=weak_password")
      {:error, reason} -> redirect(conn, to: "#{base}?error=#{invite_error_code(reason)}")
    end
  end

  # -- private: mods (mirror the LiveViews' own `mods/1`) ----------------------

  defp register_mods(%Mount{} = mount) do
    %{
      org: Mount.resource(mount, Org),
      credential: Mount.resource(mount, Credential),
      user: Mount.resource(mount, User),
      membership: Mount.resource(mount, Membership),
      auth_token: Mount.resource(mount, AuthToken),
      repo: mount.repo
    }
  end

  defp reset_request_mods(%Mount{} = mount) do
    %{
      credential: Mount.resource(mount, Credential),
      user: Mount.resource(mount, User),
      auth_token: Mount.resource(mount, AuthToken),
      repo: mount.repo
    }
  end

  defp reset_mods(%Mount{} = mount) do
    %{
      credential: Mount.resource(mount, Credential),
      auth_token: Mount.resource(mount, AuthToken),
      session: Mount.resource(mount, Session),
      user: Mount.resource(mount, User),
      user_identity: Mount.resource(mount, UserIdentity),
      repo: mount.repo
    }
  end

  # `consume/3` revokes EVERY session of the credential; `on_sessions_revoked` also tears down
  # the LiveView sockets those sessions hold open (ARCH-13).
  defp reset_mods(%Mount{} = mount, conn) do
    Map.put(reset_mods(mount), :on_sessions_revoked, &Samen.Web.Auth.SessionSockets.disconnect(conn, &1))
  end

  # An accept of an account whose address was never confirmed revokes every session of it: `on_sessions_revoked`
  # closes the LiveView sockets those sessions hold open, as the reset does.
  defp invite_mods(%Mount{} = mount, conn) do
    Map.put(invite_mods(mount), :on_sessions_revoked, &Samen.Web.Auth.SessionSockets.disconnect(conn, &1))
  end

  defp invite_mods(%Mount{} = mount) do
    %{
      invitation: Mount.resource(mount, Invitation),
      credential: Mount.resource(mount, Credential),
      user: Mount.resource(mount, User),
      membership: Mount.resource(mount, Membership),
      auth_token: Mount.resource(mount, AuthToken),
      user_identity: Mount.resource(mount, UserIdentity),
      session: Mount.resource(mount, Session),
      repo: mount.repo
    }
  end

  # -- private ----------------------------------------------------------------

  # One mail dispatch through the Delivery chokepoint. A blocked or failed dispatch never changes the answer the
  # person gets; it is reported by NAME and cause (`Samen.Observability.Failure`: no address, no token).
  # At most one "account exists" notice per address per hour (`:account_exists_notice`, keyed on the blind index). A
  # limited sign-up skips the dispatch silently: the answer is the same either way.
  defp notice_allowed?(email) do
    case Samen.Auth.BlindIndex.compute(email) do
      {:ok, bidx} -> RateLimit.check(:account_exists_notice, :email_bidx, bidx) == :ok
      _ -> true
    end
  end

  # `allowed?` (the notice limiter) runs inside the same guarded call as the dispatch: a limiter that fails leaves the
  # answer unchanged, like a dispatch that fails.
  defp send_mail(context, opts, allowed? \\ fn -> true end) do
    case safely(fn -> if allowed?.(), do: AuthMailer.dispatch_later(context, opts), else: {:ok, :skipped} end) do
      {:ok, _receipt} -> :ok
      {:error, reason} -> Failure.report_write(:signup_mail_dispatch, nil, reason)
    end
  end

  # Every exception is caught here, on purpose: the answer to a sign-up or a resend must be the same for a known and
  # an unknown address, and the work behind them (a dispatch, a lookup, a mint) differs, so an exception that
  # escaped on one path only would tell a caller which address has an account. The caller reports the failure by
  # name (`:signup_mail_dispatch` or `:verify_mail_dispatch`); `Samen.Observability.Failure` logs the exception's
  # MODULE name only, never its message, which can carry the values being processed; an exit or a throw is reported by
  # its kind and nothing else.
  defp safely(fun) do
    fun.()
  rescue
    e -> {:error, e}
  catch
    kind, _ -> {:error, kind}
  end

  defp reset_rate_limit(email) do
    case Samen.Auth.BlindIndex.compute(email) do
      {:ok, bidx} -> RateLimit.check(:token_request_account, :email_bidx, bidx)
      _ -> :ok
    end
  end

  defp invite_error_code(:expired), do: "expired"
  defp invite_error_code(:revoked), do: "revoked"
  defp invite_error_code(:already_accepted), do: "already_accepted"
  defp invite_error_code(:suspended_member), do: "suspended"
  defp invite_error_code(:address_taken), do: "account_exists"
  defp invite_error_code(_), do: "invalid"

  defp signup_path(conn), do: conn.private[:samen_signup_path] || "/signup"
  defp reset_path(conn), do: conn.private[:samen_reset_path] || "/reset"
  defp invite_path(conn), do: conn.private[:samen_invite_path] || "/invite"

  defp remote_ip(%Plug.Conn{remote_ip: ip}) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp remote_ip(_), do: "unknown"

  defp trim(v) when is_binary(v), do: String.trim(v)
  defp trim(_), do: nil
end
