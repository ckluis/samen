defmodule Samen.Web.Auth.Reauth do
  @moduledoc """
  The web half of `Samen.Identity.Reauth`, shared by the pages that change a person's own sign-in (the password page and
  the two-factor page): WHO asks, what the person is asked for, the limits, and the record of a failed or
  recovery-code confirmation.

  The limits are the ones a sign-in has, per credential: an authenticator or recovery code counts against
  `:totp_verify_credential`, the same budget `POST /2fa` spends, and the current password against
  `:password_change_credential`, one budget for both pages. An attempt over the limit is refused before anything is
  checked.
  """

  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Identity.Reauth, as: Core
  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify
  alias Samen.Web.Auth
  alias Samen.Web.Auth.SessionSockets
  alias Samen.Web.Auth.Totp
  alias Samen.Web.Mount
  alias Samen.Web.RateLimit
  alias Samen.Web.Reads.Guard

  require Ash.Query

  @doc "The credential and session of the caller's own signed-in session, or `:error` (nobody, or a read that failed)."
  @spec principal(Plug.Conn.t(), Mount.t()) :: {:ok, %{credential_id: String.t(), session_id: String.t()}} | :error
  def principal(conn, mount) do
    conn = Plug.Conn.fetch_session(conn)

    case Auth.resolve_principal(Plug.Conn.get_session(conn), %{session: Mount.resource(mount, Session)}) do
      {:ok, %{credential_id: id, session_id: _} = principal} when is_binary(id) -> {:ok, principal}
      _ -> :error
    end
  rescue
    e ->
      # Fail-CLOSED: no resolvable credential ⇒ the request is refused, never run against another credential.
      Guard.report(:reauth_principal, nil, e)
      :error
  end

  @doc "What the pages ask the owner of `credential_id` for (`Samen.Identity.Reauth.asks/1`), and whether two-factor is on."
  @spec status(Mount.t(), String.t() | nil) :: {:ok, %{asks: atom(), two_factor?: boolean()}} | {:error, :not_found | :unavailable}
  def status(_mount, nil), do: {:error, :not_found}

  def status(mount, credential_id) do
    Guard.run(:reauth_status, nil, fn ->
      Mount.resource(mount, Credential)
      |> Ash.Query.filter(id == ^credential_id)
      |> Ash.Query.select([:id, :password_hash, :totp_enabled_at])
      |> Ash.Query.limit(1)
      # authz-scope: the caller's own credential, named by their authenticated session (<=1 row)
      |> Ash.read!(authorize?: false)
    end)
    |> case do
      {:ok, [credential]} -> {:ok, %{asks: Core.asks(credential), two_factor?: not is_nil(credential.totp_enabled_at)}}
      {:ok, []} -> {:error, :not_found}
      {:error, _} -> {:error, :unavailable}
    end
  end

  @doc "The modules `Samen.Identity.Reauth` and `Samen.Identity.PasswordChange` work with, for this mount and caller."
  @spec mods(Plug.Conn.t(), Mount.t(), String.t()) :: map()
  def mods(conn, mount, credential_id) do
    totp = %{credential: Mount.resource(mount, Credential), repo: mount.repo}

    Map.merge(totp, %{
      user: Mount.resource(mount, User),
      session: Mount.resource(mount, Session),
      auth_token: Mount.resource(mount, AuthToken),
      on_sessions_revoked: &SessionSockets.disconnect(conn, &1),
      check_code: fn code ->
        with :ok <- RateLimit.check(:totp_verify_credential, :credential, to_string(credential_id)),
             do: Totp.verify_factor(totp, credential_id, code)
      end
    })
  end

  @doc """
  Ask for the confirmation and run `change` under it (`Samen.Identity.Reauth.run/4`), counting a password against its
  limit. `failed` names the audit event of a failed confirmation (`auth.<failed>`).
  """
  @spec run(Plug.Conn.t(), Mount.t(), String.t(), term(), String.t(), (map() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def run(conn, mount, credential_id, answer, failed, change) do
    with {:ok, asked} <- status(mount, credential_id),
         :ok <- limit(asked.asks, credential_id) do
      conn
      |> mods(mount, credential_id)
      |> Core.run(credential_id, text(answer), change)
      |> record(mount, credential_id, failed)
    end
  end

  # A code is counted where it is checked (`mods/3`).
  defp limit(:password, credential_id), do: limit_password(credential_id)
  defp limit(_asks, _credential_id), do: :ok

  @doc "Count one use of the current password: `:ok` or `{:error, :rate_limited}`."
  @spec limit_password(String.t()) :: :ok | {:error, :rate_limited}
  def limit_password(credential_id), do: RateLimit.check(:password_change_credential, :credential, to_string(credential_id))

  @doc """
  Record what a confirmation left behind: a failed one bumps the durable failure counter and writes one audit row per
  window; one made with a recovery code writes `auth.recovery_code_used` and its notice. Answers without the proof.
  """
  @spec record({:ok, Core.proof(), term()} | {:error, term()}, Mount.t(), String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def record({:ok, proof, result}, mount, credential_id, _failed) do
    if proof == :recovery do
      Audit.auth_event(mount.repo, event: "auth.recovery_code_used", subject_id: credential_id, actor_id: credential_id)

      Notify.notify_credential(
        Mount.resource(mount, User),
        credential_id,
        "recovery_code_used",
        fn -> gettext("A recovery code was used to confirm a change to how you sign in. If this wasn't you, secure your account immediately.") end
      )
    end

    {:ok, result}
  end

  def record({:error, reason} = error, mount, credential_id, failed) when reason in [:wrong_password, :wrong_code] do
    key = to_string(credential_id)
    {_limit, window_ms} = RateLimit.limit_for(:login_failed_audit)

    if RateLimit.bump(:login_failed_audit, :reauth, key) == 1,
      do: Audit.auth_event(mount.repo, event: "auth.#{failed}", subject_id: credential_id, actor_id: credential_id)

    Samen.Identity.LoginFailure.bump!(Mount.resource(mount, LoginFailure), :credential, key, div(window_ms, 1000))
    error
  end

  def record({:error, _reason} = error, _mount, _credential_id, _failed), do: error

  @doc "A posted field as text; anything that is not a string is empty."
  @spec text(term()) :: String.t()
  def text(value) when is_binary(value), do: value
  def text(_value), do: ""
end
