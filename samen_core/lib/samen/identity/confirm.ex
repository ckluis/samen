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

  use Gettext, backend: Samen.Gettext

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.SessionRevoke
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
          required(:user_identity) => module(),
          required(:session) => module(),
          optional(:user) => module(),
          optional(:login_failure) => module(),
          optional(:after_claim) => (-> :ok | {:error, term()}),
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

  @doc """
  What a sign-in rests on, as `Samen.Auth.SessionCreate.create/3` takes it (`:proved`) and compares it again: the fingerprint of the
  password, and for an account without one whether its address is confirmed. A reset, a proof of the address and the deletion of the
  account each change it.
  """
  @spec sign_in_basis(map()) :: String.t()
  def sign_in_basis(%{password_hash: hash}) when is_binary(hash), do: password_fingerprint(hash)
  def sign_in_basis(%{verified_at: nil}), do: "no password, not confirmed"
  def sign_in_basis(_credential), do: "no password"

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

  @doc "Is the link with `raw_token` still good? Reads only."
  @spec open?(%{required(:auth_token) => module(), optional(atom()) => term()}, String.t()) :: boolean()
  def open?(mods, raw_token) when is_binary(raw_token), do: TokenConsume.live_rows(mods.auth_token, :email_verify, {:digest, TokenMint.digest(raw_token)}) != []

  @doc """
  Consume a raw `:email_verify` token (`POST /verify/:token`): atomic
  single-use/expiring consume (`Samen.Auth.TokenConsume`), then sets
  `Credential.verified_at` and audits `auth.email_verified`. `{:error,
  :invalid_token}` for an absent, expired, wrong-context, or already-consumed
  token — one generic outcome, no distinguishing signal (mirrors the token
  scheme's anti-replay-oracle posture).
  """
  @spec consume(String.t(), mods) :: {:ok, term()} | {:error, :invalid_token}
  def consume(raw_token, %{} = mods) when is_binary(raw_token) do
    with :ok <- require_proof_mods(mods) do
      digest = TokenMint.digest(raw_token)

      case TokenConsume.consume_once(mods.auth_token, digest, :email_verify) do
        {:ok, auth_token} -> mark_verified(mods, auth_token)
        :error -> {:error, :invalid_token}
      end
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
          {:ok, term()} | {:error, :invalid_code | :locked | :account_locked | :identity_mods_missing}
  def consume_code(credential_id, code, %{login_failure: _} = mods, opts \\ [])
      when is_binary(credential_id) and is_binary(code) do
    with :ok <- require_proof_mods(mods) do
      consume_code_checked(credential_id, code, mods, opts)
    end
  end

  defp consume_code_checked(credential_id, code, mods, opts) do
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
    # the rows are written after the answer too, so the answer takes no longer for an address that has an account
    with {:ok, _receipt_or_queued} <- AuthMailer.prepare_later(:email_verify, fn -> mint_verify(mods, credential, bidx) end), do: {:ok, :sent}
  end

  defp mint_verify(mods, credential, bidx) do
    with {:ok, minted} <- mint(mods, credential.id, bidx) do
      # The raw token and the code are threaded into `AuthMailer.dispatch_later/3`, which renders them into the email body
      # (the code, and the `/verify/:token` link) — neither is logged nor returned from this function (`resend/2`'s
      # public contract is the uniform `{:ok, :sent}`; they exist only on this stack and in the transient,
      # non-persisted delivery content AuthMailer builds).
      # The send happens after the caller's answer (`AuthMailer.dispatch_later/3`); only a pair that was SENT ends the
      # pairs minted before it (in the strict order of mint instant, then id): a blocked or failed dispatch revokes
      # nothing, and of requests made at the same instant exactly one pair works.
      revoke_older = fn ->
        for {context, row} <- [email_verify: minted.link_row, confirm_code: minted.code_row] do
          case TokenConsume.revoke_unused(mods.auth_token, credential.id, context, row) do
            {:ok, _count} -> :ok
            {:error, reason} -> Samen.Observability.Failure.report_write(:verify_token_revoke, nil, reason)
          end
        end
      end

      {:ok, [credential_id: credential.id, raw_token: minted.raw_token, code: minted.code, mods: mods], revoke_older}
    end
  end

  defp mark_verified(mods, auth_token), do: verify_credential(mods, auth_token.credential_id)

  @proof_mods [:credential, :auth_token, :repo, :user_identity, :session]

  @doc """
  The options every proof of an address needs: the credential and token resources, the repo, and the identity and
  session resources the proof retires through. A missing key is `{:error, :identity_mods_missing}` before anything is
  written or spent.
  """
  @spec require_proof_mods(map()) :: :ok | {:error, :identity_mods_missing}
  def require_proof_mods(mods) do
    if Enum.all?(@proof_mods, &is_atom(Map.get(mods, &1))) and
         Enum.all?(@proof_mods, &(not is_nil(Map.get(mods, &1)))),
       do: :ok,
       else: {:error, :identity_mods_missing}
  end

  @doc """
  Prove the address of `credential_id`: the ONE event `verified_at` nil to set. The confirm link, the confirm code, a
  completed password reset and a verified identity-provider claim all end here (`Samen.Identity.Reset` and
  `Samen.Identity.OidcLink` call `prove/3` inside their own transaction and `finish_proof/4` after it commits).

  The credential row is locked and `verified_at` is written only where it is empty; whether this call wrote it
  decides whether the retirement runs, so two proofs at once retire exactly once and an identity bound after the first proof is never touched. A
  credential that was already confirmed is not rewritten and loses nothing.

  What a proof retires (in the same transaction, all or nothing): every identity bound to the credential; every
  session of it and every pending second-factor sign-in that has not been completed; and, when the credential had no password before the proof or
  the proof is a completed password reset (`reset: true`), its second factor (secret and recovery codes). A proof by
  the code or the link on a credential that has a password keeps its second factor. API keys an account created are
  not touched.

  `{:ok, updated}`; the socket notice of the revoked sessions (`mods[:on_sessions_revoked]`) goes out after the
  transaction committed.
  """
  @spec verify_credential(map(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def verify_credential(mods, credential_id, opts \\ []) when is_binary(credential_id) do
    with :ok <- require_proof_mods(mods),
         {:ok, proof} <- in_transaction(mods, fn -> prove(mods, credential_id, opts) end) do
      finish_proof(mods, credential_id, proof, opts)
      {:ok, proof.credential}
    end
  end

  defp in_transaction(mods, fun) do
    case mods.repo.transaction(fn ->
           case fun.() do
             {:ok, value} -> value
             {:error, reason} -> mods.repo.rollback(reason)
           end
         end) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The transactional half of `verify_credential/3`; call it inside a transaction. Returns
  `{:ok, %{credential:, changed?:, digests:, retired:}}`: `changed?` says whether this call set `verified_at`,
  `digests` are the token digests of the sessions it revoked, `retired` counts what went (for the audit row).
  """
  @spec prove(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def prove(mods, credential_id, opts \\ []) do
    with :ok <- require_proof_mods(mods),
         :ok <- require_transaction(mods),
         {:ok, state, credential} <- claim(mods, credential_id) do
      case state do
        :unchanged ->
          {:ok, %{credential: credential, changed?: false, digests: [], retired: %{}}}

        :changed ->
          factors? = Keyword.get(opts, :reset, false) or is_nil(credential.password_hash)

          with {:ok, digests, retired} <- retire(mods, credential, factors?) do
            {:ok, %{credential: credential, changed?: true, digests: digests, retired: retired}}
          end
      end
    end
  end

  defp require_transaction(mods), do: if(mods.repo.in_transaction?(), do: :ok, else: {:error, :not_in_transaction})

  # The one decision: the credential row is read under `FOR NO KEY UPDATE` (the lock the write of `verified_at` needs
  # anyway; unlike `FOR UPDATE` it does not make an insert of a session or token row that references the credential
  # wait), so a second proof of the same address waits for the first to commit and then reads `verified_at` set: only
  # the call that finds it empty writes it and retires. (An atomic `UPDATE ... WHERE verified_at IS NULL` is not available
  # on a credential: `Samen.Vault.Change` is on every update action of a resource with vaulted fields and is not
  # atomic.)
  defp claim(mods, credential_id) do
    case lock_claim(mods, credential_id) do
      {:ok, %{verified_at: nil} = credential} ->
        with :ok <- after_claim(mods) do
          write_proof(credential)
        end

      {:ok, credential} ->
        {:ok, :unchanged, credential}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Take the credential's claim lock: read the row under `FOR NO KEY UPDATE` and return it (`{:ok, credential}`, with
  `:id`, `:verified_at`, `:password_hash`, `:hash_scheme`, `:totp_enabled_at`, `:totp_secret`), or `{:error, :invalid_token}` when no
  credential has that id. It is the lock a proof takes before it writes `verified_at`; every join of the credential into
  an organisation (`Samen.Identity.Invite.accept/3`, `Samen.Identity.AccountCreate.join/4`) takes it in its own
  transaction, so two joins of one credential run one after the other. Call it inside a transaction.
  """
  @spec lock_claim(map(), String.t()) :: {:ok, map()} | {:error, :invalid_token | :not_in_transaction}
  def lock_claim(mods, credential_id) when is_binary(credential_id) do
    with :ok <- require_transaction(mods) do
      mods.credential
      |> Ash.Query.filter(id == ^credential_id)
      |> Ash.Query.ensure_selected([:id, :verified_at, :password_hash, :hash_scheme, :totp_enabled_at, :totp_secret])
      |> Ash.Query.lock("FOR NO KEY UPDATE")
      |> Ash.read!(authorize?: false)
      |> case do
        [credential] ->
          after_lock(mods)
          {:ok, credential}

        [] ->
          {:error, :invalid_token}
      end
    end
  end

  # TEST-ONLY seam (like `after_claim/1`): `mods[:after_lock]`, a zero-arity function, runs while the claim lock is held.
  defp after_lock(mods) do
    case Map.get(mods, :after_lock) do
      fun when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  defp write_proof(credential) do
    credential
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:verified_at, DateTime.utc_now() |> DateTime.truncate(:second))
    |> Ash.update()
    |> case do
      {:ok, updated} -> {:ok, :changed, updated}
      {:error, reason} -> {:error, reason}
    end
  end

  # TEST-ONLY seam (the `Register` `:after_precheck` precedent): `mods[:after_claim]`, a zero-arity function, runs
  # while the credential row is locked, between the read that finds `verified_at` empty and its write; it returns `:ok` or `{:error, reason}` (which rolls the proof back).
  defp after_claim(mods) do
    case Map.get(mods, :after_claim) do
      fun when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  defp retire(mods, credential, factors?) do
    cid = credential.id

    with {:ok, identities} <- OidcLink.remove_identities(mods, cid),
         # read under the claim lock: a sign-in that held the credential (`SessionCreate`, `OidcLink.with_live_identity/4`)
         # committed its session before the claim could proceed, so the notice names it as well as the revoke
         digests = SessionRevoke.live_token_digests(mods.session, cid),
         :ok <- SessionRevoke.revoke_all(mods.session, cid),
         {:ok, pending} <- TokenConsume.revoke_all_unused(mods.auth_token, cid, [:totp_pending]),
         {:ok, factors} <- retire_factors(mods, credential, factors?) do
      {:ok, digests, %{identities: identities, sessions: length(digests), pending: pending, factors: factors}}
    end
  end

  # An enrollment that was started and not finished (a stored secret, `totp_enabled_at` empty) goes with a finished one.
  defp retire_factors(mods, %{totp_enabled_at: at, totp_secret: secret} = credential, true)
       when not is_nil(at) or not is_nil(secret) do
    case Samen.Identity.Totp.disable(Map.take(mods, [:credential, :repo]), credential.id) do
      {:ok, _} -> {:ok, 1}
      {:error, reason} -> {:error, reason}
    end
  end

  defp retire_factors(_mods, _credential, _factors?), do: {:ok, 0}

  @doc """
  The effects of a proof that follow its commit: the audit rows, the unused link and code, the welcome notice and the
  socket notice of the revoked sessions (once per session). `opts[:notify_sessions]` (default `true`) is turned off by
  a caller that sends the socket notice itself (`Samen.Identity.Reset`).
  """
  @spec finish_proof(map(), String.t(), map(), keyword()) :: :ok
  def finish_proof(_mods, _credential_id, %{changed?: false}, _opts), do: :ok

  def finish_proof(mods, credential_id, %{changed?: true} = proof, opts) do
    # first: the sockets of the revoked sessions close before anything else that follows the commit can fail
    if Keyword.get(opts, :notify_sessions, true), do: SessionRevoke.notify_revoked(mods, proof.digests)

    Audit.auth_event(mods.repo,
      event: "email_verified",
      subject_id: credential_id,
      actor_id: credential_id
    )

    if Enum.any?(proof.retired, fn {_what, count} -> count > 0 end) do
      Audit.auth_event(mods.repo,
        event: "address_proof_retired",
        subject_id: credential_id,
        actor_id: credential_id,
        detail:
          "identities=#{proof.retired.identities} sessions=#{proof.retired.sessions} pending=#{proof.retired.pending} factors=#{proof.retired.factors}"
      )
    end

    # The link and the code the person did not use die with the confirmation.
    case TokenConsume.revoke_all_unused(mods.auth_token, credential_id, [:email_verify, :confirm_code]) do
      {:ok, _count} -> :ok
      {:error, reason} -> Samen.Observability.Failure.report_write(:verify_token_revoke, nil, reason)
    end

    notify_verified(mods, credential_id)
    :ok
  end

  # ADR-035 §5 A10 (T09) — the notify HALF, additive alongside the audit
  # write above. `mods[:user]` is OPTIONAL (see moduledoc): absent means "no
  # notify seam wired for this caller," a quiet no-op, never an error.
  defp notify_verified(%{user: user_mod}, credential_id) when not is_nil(user_mod) do
    Notify.notify_credential(
      user_mod,
      credential_id,
      "email_verified",
      fn -> gettext("Your email address has been verified.") end
    )
  end

  defp notify_verified(_mods, _credential_id), do: :ok
end
