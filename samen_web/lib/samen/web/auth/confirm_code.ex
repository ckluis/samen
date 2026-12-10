defmodule Samen.Web.Auth.ConfirmCode do
  @moduledoc """
  The web side of confirming an email by a six-digit code before the first sign-in (the kernel is
  `Samen.Identity.Confirm`): the pending marker in the signed session, and the one "send a new code" request.

  ## The marker

  The code page (`Samen.Web.Auth.ConfirmCodeLive`, `GET /verify/code`) is about one account, named by a marker in the
  session (the key is `Samen.Web.Auth.confirm_pending_key/0`; the session cookie is signed, and encrypted in a
  generated app), the way the TOTP pending token names the account of the second-factor page:

      %{cid: credential id, email: what the person typed, exp: unix seconds, tries: wrong codes shown,
        remember: boolean, return_to: path or nil, fp: fingerprint}

  A marker names a REAL credential only where this browser proved the password: it created the credential in this
  very request (sign-up), or it signed in with the right password for an unconfirmed account. Every other case gets a
  DECOY: a marker of the same shape whose `cid` is a fresh random id that names no credential, so the kernel never
  finds a code row for it and nothing typed can verify it. The marker carries nothing that tells the two apart.

  A real marker is bound to the password it proved: `fp` is a truncated SHA-256 of the credential's stored password
  hash (`Samen.Identity.Confirm.password_fingerprint/1`; never the hash). A decoy carries a random value of the same
  length. `Samen.Web.Auth.SessionController.verify_code/2` treats a marker whose `fp` no longer matches the
  credential's current hash (the password was reset) exactly like a decoy.

  `exp` is the code lifetime from when the marker was made (or refreshed by a new code). `tries` only chooses the
  wording after repeated wrong codes, the same for both kinds; the limit that holds is the code row's own attempt
  count in the database (`Samen.Identity.Confirm.consume_code/3`). The marker is dropped by
  `Samen.Web.Auth.start_signed_in_session/2` and by `Samen.Web.Auth.log_out/1`.

  ## A new code

  `request/2` is the one way the code page, the sign-in of an unconfirmed account and `POST /verify/resend` ask for a
  fresh code and link: one `:token_request_account` limit keyed on the blind index of the address, then
  `Samen.Identity.Confirm.resend/2`, which answers alike for a known, an unknown and an already-confirmed address.
  """

  import Plug.Conn

  alias Samen.Auth.BlindIndex
  alias Samen.Identity.Confirm
  alias Samen.Observability.Failure
  alias Samen.Web.Auth
  alias Samen.Web.Mount
  alias Samen.Web.RateLimit

  @max_email_length 254
  @max_return_length 512

  @type marker :: %{
          cid: String.t(),
          email: String.t(),
          exp: integer(),
          tries: non_neg_integer(),
          remember: boolean(),
          return_to: String.t() | nil,
          fp: String.t()
        }

  @doc "Where the code page is mounted for this request's host."
  @spec code_path(Plug.Conn.t()) :: String.t()
  def code_path(conn), do: conn.private[:samen_code_path] || "/verify/code"

  @doc """
  A marker for the credential `credential_id`, made now. `email` is what the person typed. Options: `:remember`
  (the remember-me choice to carry through the sign-in), `:return_to` (the requested landing, sanitised when the
  sign-in finishes) and `:fingerprint` (the password fingerprint a real marker proves; random when absent).
  """
  @spec marker(String.t(), String.t(), keyword()) :: marker()
  def marker(credential_id, email, opts \\ []) when is_binary(credential_id) and is_binary(email) do
    %{
      cid: credential_id,
      email: String.slice(email, 0, @max_email_length),
      exp: now() + Confirm.code_ttl_seconds(),
      tries: 0,
      remember: Keyword.get(opts, :remember, false) == true,
      return_to: opts |> Keyword.get(:return_to) |> bounded_return(),
      fp: Keyword.get_lazy(opts, :fingerprint, &Confirm.random_fingerprint/0)
    }
  end

  @doc "A marker of the same shape as `marker/3` that names no credential and can never verify."
  @spec decoy(String.t(), keyword()) :: marker()
  def decoy(email, opts \\ []), do: marker(Ecto.UUID.generate(), email, opts)

  @doc "Put `marker` in the session of the conn's browser, on a renewed session id."
  @spec start(Plug.Conn.t(), marker()) :: Plug.Conn.t()
  def start(conn, marker) do
    conn |> configure_session(renew: true) |> put(marker)
  end

  @doc "Replace the marker in the session without renewing it."
  @spec put(Plug.Conn.t(), marker()) :: Plug.Conn.t()
  def put(conn, marker), do: put_session(conn, Auth.confirm_pending_key(), marker)

  @doc "The live marker of a session map, or `:none` when there is none, it expired, or it is not a marker."
  @spec fetch(map() | nil) :: {:ok, marker()} | :none
  def fetch(session) when is_map(session) do
    case Map.get(session, Auth.confirm_pending_key()) do
      %{cid: cid, email: email, exp: exp, tries: tries, remember: remember, return_to: return_to, fp: fp} = marker
      when is_binary(cid) and is_binary(email) and is_integer(exp) and is_integer(tries) and tries >= 0 and
             is_boolean(remember) and (is_binary(return_to) or is_nil(return_to)) and is_binary(fp) ->
        if exp > now(), do: {:ok, marker}, else: :none

      _ ->
        :none
    end
  end

  def fetch(_session), do: :none

  @doc "The marker after one more wrong code."
  @spec failed(marker()) :: marker()
  def failed(%{tries: tries} = marker), do: %{marker | tries: tries + 1}

  @doc "The marker for a new code: the lifetime starts again and the wrong codes shown are forgotten."
  @spec refresh(marker()) :: marker()
  def refresh(marker), do: %{marker | exp: now() + Confirm.code_ttl_seconds(), tries: 0}

  @doc "Whether the wrong codes shown reach the limit (the wording only; the row's own count is what holds)."
  @spec capped?(marker()) :: boolean()
  def capped?(%{tries: tries}), do: tries >= Confirm.max_code_attempts()

  @doc "The kernel mods a confirm call needs, from the host's mount."
  @spec mods(Mount.t()) :: map()
  def mods(%Mount{} = mount) do
    %{
      credential: Mount.resource(mount, Credential),
      auth_token: Mount.resource(mount, AuthToken),
      login_failure: Mount.resource(mount, LoginFailure),
      repo: mount.repo
    }
  end

  @doc """
  Ask for a new code and link for `email`: `:throttled` when the address is over its `:token_request_account` limit
  (the limiter keys on the supplied address whether or not it has an account) or, when a `key` is given (a marker's
  `cid`: a credential id, or a decoy's id), when that key has spent its durable budget of new codes
  (`Samen.Identity.Confirm.spend_mint/2`, 10 per 24 hours); otherwise `:sent`, for a known, an unknown and an
  already-confirmed address alike. Without a key (`POST /verify/resend`) a credential over its own budget is also
  answered `:sent`, so the answer tells nothing about the address. A failure of the mail dispatch is reported by name
  and never changes the answer.
  """
  @spec request(Mount.t(), String.t(), String.t() | nil) :: :sent | :throttled
  def request(%Mount{} = mount, email, key \\ nil) when is_binary(email) do
    with :ok <- rate_limit(email),
         :ok <- spend(mount, key) do
      case safely(fn -> Confirm.resend(email, mods(mount), spent_key: key) end) do
        {:ok, :sent} -> :sent
        {:ok, :capped} -> if key, do: :throttled, else: :sent
        {:error, reason} ->
          Failure.report_write(:verify_mail_dispatch, nil, reason)
          :sent
      end
    else
      {:error, :rate_limited} -> :throttled
    end
  end

  defp spend(_mount, nil), do: :ok

  defp spend(mount, key) do
    case Confirm.spend_mint(mods(mount), key) do
      :ok -> :ok
      :capped -> {:error, :rate_limited}
    end
  end

  defp rate_limit(email) do
    case BlindIndex.compute(email) do
      {:ok, bidx} -> RateLimit.check(:token_request_account, :email_bidx, bidx)
      _ -> :ok
    end
  end

  # Every exception is caught here, on purpose: the answer to a request for a new code must be the same for a known
  # and an unknown address, and the work behind them differs, so an exception that escaped on one path only would
  # tell a caller which address has an account. The caller's failure report names the failure and its kind only.
  defp safely(fun) do
    fun.()
  rescue
    e -> {:error, e}
  catch
    kind, _ -> {:error, kind}
  end

  defp bounded_return(path) when is_binary(path) and byte_size(path) <= @max_return_length, do: path
  defp bounded_return(_), do: nil

  defp now, do: System.os_time(:second)
end
