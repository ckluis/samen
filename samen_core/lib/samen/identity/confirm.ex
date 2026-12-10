defmodule Samen.Identity.Confirm do
  @moduledoc """
  A2 — Email verification (ADR-035 §5 A2). The tokenized confirm loop on the
  §4.2 scheme: `resend/2` mints a fresh `:email_verify` `AuthToken` for an
  unverified credential and dispatches it through `Samen.Delivery.AuthMailer`
  (honoring its current `:blocked` fail-honest state — `Samen.Identity.Register`
  mints the SIGNUP-time token inline inside A1's own transaction but does not
  dispatch it; this covers the independent resend path). `consume/2` is `GET
  /verify/:token`'s atomic single-use, expiring consume: sets
  `Credential.verified_at`, audits `auth.email_verified` AND (T09, ADR-035 §5
  A10) dispatches the `auth.email_verified` welcome notification through
  `Samen.Scopes.Identity.Notify` — the notify HALF of A10, additive and
  best-effort (see `Notify`'s moduledoc: a notify failure never unwinds the
  verify).

  ## The code and the link

  One mint (`mint/3`, used by sign-up and by `resend/2`) makes both ways to confirm: the `:email_verify` link token
  and a six-digit `:confirm_code` row, stored as the digest of the credential id together with the code
  (`Samen.Auth.TokenMint.code_digest/2`). `consume_code/4` takes the code: it reads THIS credential's live code
  rows (never a lookup by digest alone), counts each comparison against the account's 24-hour window and the attempt
  against the row in the durable `Samen.Identity.LoginFailure` counter (one atomic upsert each; the 5th wrong attempt
  revokes the row), then compares the digests in constant time. The code and the link end in the same `mark_verified/2`, which makes
  whatever the person did not use unusable.

  ## `mods[:user]` — OPTIONAL (A10 notify seam)

  `mods.user` is not required by `consume/2`'s core contract (every caller
  that omits it keeps working exactly as before T09 — the notify half is a
  pure ADD, never a behavior change on the verify itself). When present, it
  resolves the credential's notification recipient
  (`Notify.notify_credential/6`); when absent, the notify half is silently
  skipped (no crash, no half-verified state either way — `verified_at` is
  set unconditionally regardless of whether a `User` mod was supplied).
  """

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.TokenConsume
  alias Samen.Auth.TokenMint
  alias Samen.Delivery.AuthMailer
  alias Samen.Identity.LoginFailure
  alias Samen.Identity.OidcLink
  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify

  require Ash.Query

  @email_verify_ttl_seconds 7 * 24 * 60 * 60
  @code_ttl_seconds 15 * 60
  @max_code_attempts 5
  # At most this many code compares per account (the credential id the marker names) per window.
  @account_compare_limit 50
  @account_compare_window_seconds 24 * 60 * 60
  @fingerprint_bytes 8

  require Ash.Expr

  @type mods :: %{
          required(:credential) => module(),
          required(:auth_token) => module(),
          required(:repo) => module(),
          optional(:user) => module(),
          optional(:login_failure) => module(),
          optional(:user_identity) => module(),
          optional(:session) => module(),
          optional(:on_sessions_revoked) => ([String.t()] -> any())
        }

  @doc """
  Whether a credential needs its address confirmed before it may have a session: it HAS a password and `verified_at` is
  empty. An account with no password (created by an identity provider) is out of scope of the code step. This is the one
  statement of the rule: the sign-in paths call it, and session resolve filters on `required_expr/0`, the same rule as
  a query expression (a test pins the two against each other).
  """
  @spec required?(map()) :: boolean()
  def required?(%{password_hash: hash, verified_at: nil}) when is_binary(hash), do: true
  def required?(_credential), do: false

  @doc "`required?/1` as a query expression over a credential (for `exists(credential, ^expr)` in a filter)."
  @spec required_expr() :: Ash.Expr.t()
  def required_expr, do: Ash.Expr.expr(not is_nil(password_hash) and is_nil(verified_at))

  @doc """
  The fingerprint of a stored password hash a real marker carries: a truncated SHA-256 of the hash (never the hash).
  A password reset changes the hash, so a marker made before it no longer matches.
  """
  @spec password_fingerprint(term()) :: String.t()
  def password_fingerprint(hash) when is_binary(hash),
    do: :crypto.hash(:sha256, hash) |> binary_part(0, @fingerprint_bytes) |> Base.encode16(case: :lower)

  def password_fingerprint(_), do: random_fingerprint()

  @doc "A random value of the same shape as `password_fingerprint/1` (what a decoy marker carries)."
  @spec random_fingerprint() :: String.t()
  def random_fingerprint, do: :crypto.strong_rand_bytes(@fingerprint_bytes) |> Base.encode16(case: :lower)

  @doc "How long a confirmation code stays usable, in seconds."
  @spec code_ttl_seconds() :: pos_integer()
  def code_ttl_seconds, do: @code_ttl_seconds

  @doc "How many attempts one confirmation code row takes before it is revoked."
  @spec max_code_attempts() :: pos_integer()
  def max_code_attempts, do: @max_code_attempts

  @doc """
  The one confirm mint: the `:email_verify` link token and the `:confirm_code` row of `credential_id`, bound to the
  address blind index `bidx`. Returns `{:ok, %{link_row:, raw_token:, code_row:, code:}}`; the raw token and the code
  exist only in this return value (and the mail the caller builds from it). Sign-up calls it inside its transaction.
  """
  @spec mint(mods, String.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def mint(%{} = mods, credential_id, bidx) when is_binary(credential_id) do
    with {:ok, link_row, raw_token} <-
           TokenMint.mint(mods.auth_token, credential_id, :email_verify, bidx, @email_verify_ttl_seconds),
         {:ok, code_row, code} <- TokenMint.mint_code(mods.auth_token, credential_id, bidx, @code_ttl_seconds) do
      {:ok, %{link_row: link_row, raw_token: raw_token, code_row: code_row, code: code}}
    end
  end

  @doc """
  Mint + dispatch a fresh `:email_verify` link and `:confirm_code` row for `email`. Uniform response
  regardless of whether the account exists or is already verified (no
  account-existence oracle, mirroring A1's duplicate-email discipline):
  `{:ok, :sent}` in both of those cases too. A resend that was sent makes the credential's unused verify tokens
  and codes minted before it unusable (`Samen.Auth.TokenConsume.revoke_unused/4`): a mint ends the pairs minted before
  it, and of requests made at the same instant exactly one pair works. Returns
  `{:error, reason}` ONLY when a token WAS minted for a real unverified account but the Delivery
  chokepoint itself is honestly blocked/failed — surfaced so a caller can
  show an operator-facing signal rather than a silently false `:sent`.
  """
  @spec resend(String.t(), mods) :: {:ok, :sent} | {:error, term()}
  def resend(email, %{} = mods) when is_binary(email) do
    with {:ok, bidx} <- BlindIndex.compute(email) do
      case find_unverified_credential(mods, bidx) do
        [credential] -> mint_and_dispatch(mods, credential, bidx)
        [] -> {:ok, :sent}
      end
    end
  end

  @doc """
  Consume a raw `:email_verify` token (`GET /verify/:token`): atomic
  single-use/expiring consume (`Samen.Auth.TokenConsume`), then sets
  `Credential.verified_at` and audits `auth.email_verified`. `{:error,
  :invalid_token}` for an absent, expired, wrong-context, or already-consumed
  token — one generic outcome, no distinguishing signal (mirrors the token
  scheme's anti-replay-oracle posture).
  """
  @spec consume(String.t(), mods) :: {:ok, term()} | {:error, :invalid_token}
  def consume(raw_token, %{} = mods) when is_binary(raw_token) do
    digest = TokenMint.digest(raw_token)

    case TokenConsume.consume_once(mods.auth_token, digest, :email_verify) do
      {:ok, auth_token} -> mark_verified(mods, auth_token)
      :error -> {:error, :invalid_token}
    end
  end

  @doc """
  Consume the six-digit code a person typed for `credential_id`: `{:ok, credential}` when it is the right code of one
  of the credential's live code rows, after counting the attempt (see the moduledoc).

    * `{:error, :invalid_code}` — the code was compared and is wrong;
    * `{:error, :locked}` — nothing was compared: the credential has no live code row (none minted, used, revoked or
      expired) or every live row has used its attempts;
    * `{:error, :account_locked}` — the account's budget of #{@account_compare_limit} comparisons of a guess with a live code
      per 24-hour window (a fixed window) is spent: nothing is compared until the window ends, whatever is typed.

  The budget is kept in `Samen.Identity.LoginFailure` (kind `:confirm_code_account`) under `credential_id` (or the
  `:counter_id` option) and the `:fingerprint` option (the password fingerprint the caller's marker carries), so a new password starts a fresh
  budget. It moves once per live row a submission is compared against (a call with no live row counts once). The link
  (`consume/2`) is not counted against it.

  `mods` needs `:login_failure` (the host's `Identity.LoginFailure`) as well as `:credential`/`:auth_token`. An id that
  names no credential gets the same lookup, count and compare as a real one and never verifies.
  """
  @spec consume_code(String.t(), String.t(), map(), keyword()) ::
          {:ok, term()} | {:error, :invalid_code | :locked | :account_locked}
  def consume_code(credential_id, code, %{login_failure: _} = mods, opts \\ [])
      when is_binary(credential_id) and is_binary(code) do
    candidate = TokenMint.code_digest(credential_id, normalize_code(code))
    # what the counters are kept under: the credential id unless the caller says otherwise (a marker whose password
    # changed looks up a stable id with no code row, and keeps its counters under its own `cid:fp`)
    counter_id = Keyword.get(opts, :counter_id, credential_id)
    account_key = "#{counter_id}:#{Keyword.get(opts, :fingerprint, "")}"

    case live_code_rows(mods, credential_id) do
      [] ->
        _ = LoginFailure.bump!(mods.login_failure, :confirm_code, counter_id, @code_ttl_seconds)
        _ = :crypto.hash_equals(candidate, candidate)

        # a call with no live row counts once against the account
        if spend_compare(mods, account_key) == :ok, do: {:error, :locked}, else: {:error, :account_locked}

      rows ->
        check_rows(rows, candidate, mods, account_key, {:error, :locked})
    end
  end

  # One comparison of a guess with a live code, counted against the account's window (a fixed 24-hour window).
  defp spend_compare(%{login_failure: login_failure}, account_key) do
    if LoginFailure.bump!(login_failure, :confirm_code_account, account_key, @account_compare_window_seconds) <=
         @account_compare_limit,
       do: :ok,
       else: :spent
  end

  # -- private -----------------------------------------------------------------

  # Whitespace a person may type around or inside the digits is dropped; anything but six digits cannot be a code,
  # and is compared (and counted) as the same wrong answer.
  defp normalize_code(code) do
    squeezed = String.replace(code, ~r/\s+/u, "")
    if Regex.match?(~r/\A[0-9]{6}\z/, squeezed), do: squeezed, else: "not-a-code"
  end

  defp live_code_rows(mods, credential_id),
    do: TokenConsume.live_rows(mods.auth_token, :confirm_code, {:credential, credential_id})

  defp check_rows([], _candidate, _mods, _account_key, result), do: result

  defp check_rows([row | rest], candidate, mods, account_key, result) do
    # the account's budget moves once per live row compared; once it is spent nothing is compared
    case spend_compare(mods, account_key) do
      :spent ->
        _ = :crypto.hash_equals(candidate, candidate)
        {:error, :account_locked}

      :ok ->
        compare_row(row, rest, candidate, mods, account_key, result)
    end
  end

  defp compare_row(row, rest, candidate, mods, account_key, result) do
    count = LoginFailure.bump!(mods.login_failure, :confirm_code, "#{row.credential_id}:#{row.id}", @code_ttl_seconds)

    cond do
      count > @max_code_attempts ->
        check_rows(rest, candidate, mods, account_key, result)

      :crypto.hash_equals(row.token_digest, candidate) ->
        case TokenConsume.consume_once(mods.auth_token, row.token_digest, :confirm_code) do
          {:ok, auth_token} -> mark_verified(mods, auth_token)
          :error -> check_rows(rest, candidate, mods, account_key, {:error, :invalid_code})
        end

      true ->
        if count >= @max_code_attempts, do: TokenConsume.consume_once(mods.auth_token, row.token_digest, :confirm_code)
        check_rows(rest, candidate, mods, account_key, {:error, :invalid_code})
    end
  end

  defp find_unverified_credential(mods, bidx) do
    mods.credential
    |> Ash.Query.filter(email_bidx == ^bidx and is_nil(verified_at))
    |> Ash.Query.ensure_selected([:id, :verified_at])
    |> Ash.Query.limit(1)
    # authz-scope: pre-auth boot-path lookup keyed on the unique email blind index
    # (<=1 credential); the org is not known before the credential resolves
    |> Ash.read!(authorize?: false)
  end

  defp mint_and_dispatch(mods, credential, bidx) do
    with {:ok, minted} <- mint(mods, credential.id, bidx) do
      # The raw token and the code are threaded into `AuthMailer.dispatch/2`, which renders them into the email body
      # (the code, and the `/verify/:token` link) — neither is logged nor returned from this function (`resend/2`'s
      # public contract is the uniform `{:ok, :sent}`; they exist only on this stack and in the transient,
      # non-persisted delivery content AuthMailer builds).
      case AuthMailer.dispatch(:email_verify,
             credential_id: credential.id,
             raw_token: minted.raw_token,
             code: minted.code
           ) do
        {:ok, _receipt} ->
          # Only a pair that was SENT ends the pairs minted before it (in the strict order of mint instant, then
          # id): a blocked or failed dispatch revokes nothing, and of requests made at the same instant exactly one
          # pair works.
          for {context, row} <- [email_verify: minted.link_row, confirm_code: minted.code_row] do
            case TokenConsume.revoke_unused(mods.auth_token, credential.id, context, row) do
              {:ok, _count} -> :ok
              {:error, reason} -> Samen.Observability.Failure.report_write(:verify_token_revoke, nil, reason)
            end
          end

          {:ok, :sent}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp mark_verified(mods, auth_token), do: verify_credential(mods, auth_token.credential_id)

  @doc """
  Prove the address of `credential_id` (the one `verified_at` write: the confirm link, the confirm code and a completed
  password reset all end here). When `verified_at` was empty, every identity bound to the credential before this moment
  is removed and its sessions are revoked in the same transaction (`Samen.Identity.OidcLink.remove_identities/2`, which
  reads `mods[:user_identity]` and `mods[:session]`); a credential whose address was already confirmed loses nothing.
  The link and the code the person did not use die with the confirmation.
  """
  @spec verify_credential(map(), String.t()) :: {:ok, term()} | {:error, term()}
  def verify_credential(mods, credential_id) when is_binary(credential_id) do
    result =
      mods.repo.transaction(fn ->
        with [credential] <-
               mods.credential
               |> Ash.Query.filter(id == ^credential_id)
               |> Ash.Query.ensure_selected([:id, :verified_at, :password_hash])
               |> Ash.read!(authorize?: false),
             {:ok, updated} <-
               credential
               |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
               |> Ash.Changeset.force_change_attribute(:verified_at, DateTime.utc_now())
               |> Ash.update(),
             {:ok, _removed} <- retire_identities(mods, credential) do
          updated
        else
          [] -> mods.repo.rollback(:invalid_token)
          {:error, reason} -> mods.repo.rollback(reason)
        end
      end)

    case result do
      {:ok, updated} ->
        Audit.auth_event(mods.repo,
          event: "email_verified",
          subject_id: credential_id,
          actor_id: credential_id
        )

        case TokenConsume.revoke_all_unused(mods.auth_token, credential_id, [:email_verify, :confirm_code]) do
          {:ok, _count} -> :ok
          {:error, reason} -> Samen.Observability.Failure.report_write(:verify_token_revoke, nil, reason)
        end

        notify_verified(mods, credential_id)

        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Identities bound while the address was not proved die with the proof; one bound after it is never here.
  defp retire_identities(mods, %{verified_at: nil, id: id}), do: OidcLink.remove_identities(mods, id)
  defp retire_identities(_mods, _credential), do: {:ok, 0}

  # ADR-035 §5 A10 (T09) — the notify HALF, additive alongside the audit
  # write above. `mods[:user]` is OPTIONAL (see moduledoc): absent means "no
  # notify seam wired for this caller," a quiet no-op, never an error.
  defp notify_verified(%{user: user_mod}, credential_id) when not is_nil(user_mod) do
    Notify.notify_credential(
      user_mod,
      credential_id,
      "email_verified",
      "Your email address has been verified."
    )
  end

  defp notify_verified(_mods, _credential_id), do: :ok
end
