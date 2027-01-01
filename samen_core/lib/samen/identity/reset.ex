defmodule Samen.Identity.Reset do
  @moduledoc """
  A3 — Password reset (ADR-035 §5 A3). `request/2`: bidx lookup, mints a
  `:password_reset` token (1h, §4.2), dispatches through
  `Samen.Delivery.AuthMailer` (honoring its current `:blocked` fail-honest
  state); uniform `{:ok, :sent}` whether or not the account exists (no
  account-existence oracle — response WORDING is identical either way, §4.4's
  A3 requirement). The not-found branch does NO hashing: unlike sign-in,
  reset-request's real (found) path never calls `Samen.Auth.Hasher` either
  (it mints a token and dispatches — no password comparison), so a dummy hash
  on the not-found branch would not mirror the found branch's cost, it would
  INVERT it (an unknown email would pay ~100-300ms MORE than a real one).
  Parity here means neither branch hashes — the same shape as
  `Samen.Identity.Confirm.resend/2`; enumeration on this surface is
  controlled by response-wording parity plus the §4.5 rate limit, not timing.
  `consume/3`: `GET/PUT
  /reset/:token` — validates the new password BEFORE touching the token (a
  doomed request never burns the single-use token), atomically
  single-use/expiring consumes it, rehashes the credential, and revokes EVERY
  session belonging to the credential (`Samen.Auth.SessionRevoke` — c3: reset
  revokes ALL sessions, including the one that requested it; the user
  re-authenticates), and ends the credential's other unused reset links and
  pending two-factor sign-ins in the same transaction. Audits BOTH the request and the completion
  (`auth.password_reset_requested` / `auth.password_reset`) AND (T09,
  ADR-035 §5 A10) dispatches the `auth.password_reset` security-notice
  notification through `Samen.Scopes.Identity.Notify` on completion — the
  notify HALF of A10, additive and best-effort (a notify failure never
  unwinds the rehash/revoke-all it rides alongside).

  ## `mods[:user]` — OPTIONAL (A10 notify seam)

  Same discipline as `Samen.Identity.Confirm`'s `mods[:user]`: not required
  by `consume/3`'s core contract, a pure ADD when present, a quiet no-op skip
  when absent — no caller that omits it changes behavior.
  """

  use Gettext, backend: Samen.Gettext

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.Hasher
  alias Samen.Auth.PasswordPolicy
  alias Samen.Auth.SessionRevoke
  alias Samen.Auth.TokenConsume
  alias Samen.Auth.TokenMint
  alias Samen.Delivery.AuthMailer
  alias Samen.Identity.Confirm
  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify

  require Ash.Query

  @password_reset_ttl_seconds 60 * 60

  @type mods :: %{
          required(:credential) => module(),
          required(:auth_token) => module(),
          required(:session) => module(),
          required(:repo) => module(),
          optional(:user) => module(),
          required(:user_identity) => module(),
          optional(:on_sessions_revoked) => ([String.t()] -> any())
        }

  @doc """
  Request a password reset for `email`. Uniform `{:ok, :sent}` whether or not
  the account exists — response WORDING never distinguishes "no such
  account" from "reset email sent." The not-found branch does no hashing:
  the found (real-account) path never hashes either (it mints a token and
  dispatches — no password comparison), so parity here means BOTH branches
  stay cheap, the same shape as `Samen.Identity.Confirm.resend/2`.
  Enumeration is controlled by response-wording parity plus the §4.5
  token-request rate limit, not by artificial timing cost. Audits
  `auth.password_reset_requested` for a real account. `{:error, reason}`
  only when the account is real and Delivery is honestly blocked/failed.
  """
  @typedoc """
  What `request/2` reads: no `:session` — revoking sessions is the reset's COMPLETION. `:user` is required: the mail
  goes to the address registered, which is read from the credential's `User` rows (`Samen.Identity.MailRecipient`); a
  request without it mails nobody.
  """
  @type request_mods :: %{
          required(:credential) => module(),
          required(:user) => module(),
          required(:auth_token) => module(),
          required(:repo) => module(),
          optional(atom()) => module()
        }

  @spec request(String.t(), request_mods) :: {:ok, :sent} | {:error, term()}
  def request(email, %{} = mods) when is_binary(email) do
    with {:ok, bidx} <- BlindIndex.compute(email) do
      case find_credential(mods, bidx) do
        [credential] ->
          mint_and_dispatch(mods, credential, bidx)

        [] ->
          {:ok, :sent}
      end
    end
  end

  @doc """
  Consume a raw `:password_reset` token with `new_password`.

  `{:error, :weak_password}` — rejected by `Samen.Auth.PasswordPolicy` BEFORE
  the token is touched (the single-use token survives a merely-weak retry).
  `{:error, :invalid_token}` — absent, expired, wrong-context, or
  already-consumed; one generic outcome, no distinguishing signal.
  """
  @spec consume(String.t(), String.t(), mods) ::
          {:ok, term()} | {:error, :weak_password | :invalid_token | term()}
  def consume(raw_token, new_password, %{} = mods) when is_binary(raw_token) do
    with :ok <- Confirm.require_proof_mods(mods),
         :ok <- PasswordPolicy.validate(new_password) do
      digest = TokenMint.digest(raw_token)

      case TokenConsume.consume_once(mods.auth_token, digest, :password_reset) do
        {:ok, auth_token} -> change_password(mods, auth_token.credential_id, new_password)
        :error -> {:error, :invalid_token}
      end
    end
  end

  # -- private -----------------------------------------------------------------

  defp find_credential(mods, bidx) do
    mods.credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id])
    |> Ash.Query.limit(1)
    # authz-scope: pre-auth password-reset lookup keyed on the unique email blind index (<=1 row)
    |> Ash.read!(authorize?: false)
  end

  defp mint_and_dispatch(mods, credential, bidx) do
    prepared = fn -> mint_reset(mods, credential, bidx) end

    # the token and the audit row are written after the answer too, so the answer takes no longer for an address that has an account
    with {:ok, _receipt_or_queued} <- AuthMailer.prepare_later(:password_reset, prepared), do: {:ok, :sent}
  end

  defp mint_reset(mods, credential, bidx) do
    with {:ok, _auth_token, raw_token} <-
           TokenMint.mint(mods.auth_token, credential.id, :password_reset, bidx, @password_reset_ttl_seconds) do
      Audit.auth_event(mods.repo,
        event: "password_reset_requested",
        subject_id: credential.id,
        actor_id: credential.id
      )

      # The raw token is threaded into `AuthMailer.dispatch/2`, which renders it
      # into the email body's `/reset/:token` link (F1/T111) — never logged nor
      # returned (the public contract is the uniform `{:ok, :sent}`; the token
      # lives only on this stack and in the transient delivery content).
      {:ok, [credential_id: credential.id, raw_token: raw_token, mods: mods], nil}
    end
  end

  @doc false
  # The password change a completed reset ends in, for `credential_id`: the password rule (`PasswordPolicy`, the one
  # sign-up applies), the new hash, the proof of the address when it was not proved yet, every session revoked (with
  # the socket notice), the account's other unused reset links and pending two-factor sign-ins ended, the `password_reset` audit row and the notice. `Samen.Identity.AccountCommand` calls it too
  # (`opts[:detail]`, e.g. `"by=server_command"`, is appended to the audit row; the mail reset passes none), so there
  # is one way to change a password. `{:error, :weak_password}` changes nothing; `{:error, :invalid_token}` when no
  # credential has that id. No web page, API route, MCP tool or automation calls it (`Samen.AccountCreateReachTest`;
  # `Samen.Identity.Invite.accept/3` is the one other caller, with the token of an invitation).
  #
  # It is `change_password_in_transaction/4` in a transaction of its own, then `finish_change_password/4`.
  @spec change_password(map(), String.t(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def change_password(mods, credential_id, new_password, opts \\ []) when is_binary(credential_id) do
    with :ok <- Confirm.require_proof_mods(mods),
         :ok <- PasswordPolicy.validate(new_password),
         {:ok, done} <-
           mods.repo.transaction(fn ->
             case change_password_in_transaction(mods, credential_id, new_password) do
               {:ok, done} -> done
               {:error, reason} -> mods.repo.rollback(reason)
             end
           end) do
      finish_change_password(mods, credential_id, done, opts)
    end
  end

  @doc false
  # The transactional half of `change_password/4`: call it inside a transaction, after the password was checked
  # against `PasswordPolicy`. The new password and the proof of the address (when it was not proved yet) are one
  # transaction: the mail the person holds reached the mailbox, so an unconfirmed address is confirmed through the one
  # proof (`Confirm.prove/3`), which also retires what was attached before it, the second factor included.
  @spec change_password_in_transaction(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def change_password_in_transaction(mods, credential_id, new_password) do
    with :ok <- Confirm.require_proof_mods(mods),
         [credential] <-
           mods.credential
           |> Ash.Query.filter(id == ^credential_id)
           |> Ash.Query.ensure_selected([:id])
           |> Ash.read!(authorize?: false) do
      {hash, scheme} = Hasher.hash(new_password)

      with {:ok, updated} <-
             credential
             |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
             |> Ash.Changeset.force_change_attribute(:password_hash, hash)
             |> Ash.Changeset.force_change_attribute(:hash_scheme, scheme)
             |> Ash.update(),
           {:ok, proof} <- Confirm.prove(mods, credential.id, reset: true),
           # c3 — revoke EVERY session, including the one that requested the reset (the user re-authenticates);
           # the digests are read in this transaction, immediately before the revoke
           digests = SessionRevoke.live_token_digests(mods.session, credential.id),
           :ok <- SessionRevoke.revoke_all(mods.session, credential.id),
           # what was issued before the new password ends with the old one: other reset links, half-done sign-ins, a change of the address
           {:ok, _count} <- TokenConsume.revoke_all_unused(mods.auth_token, credential.id, [:password_reset, :totp_pending, :email_change]) do
        {:ok, %{credential: updated, proof: proof, digests: digests}}
      end
    else
      [] -> {:error, :invalid_token}
      {:error, _} = error -> error
    end
  end

  @doc false
  # What follows the commit of `change_password_in_transaction/3`: the socket notice, the proof's audit rows, the
  # `password_reset` audit row and the notice. `{:ok, credential}`.
  @spec finish_change_password(map(), String.t(), map(), keyword()) :: {:ok, term()}
  def finish_change_password(mods, credential_id, %{credential: updated, proof: proof, digests: digests}, opts \\ []) do
    SessionRevoke.notify_revoked(mods, Enum.uniq(digests ++ proof.digests))
    Confirm.finish_proof(mods, credential_id, proof, notify_sessions: false)

    Audit.auth_event(mods.repo,
      event: "password_reset",
      subject_id: credential_id,
      actor_id: credential_id,
      detail: Keyword.get(opts, :detail)
    )

    notify_reset(mods, credential_id)

    {:ok, updated}
  end

  # ADR-035 §5 A10 (T09) — the notify HALF, additive alongside the audit
  # write above. `mods[:user]` is OPTIONAL (see moduledoc): absent means "no
  # notify seam wired for this caller," a quiet no-op, never an error.
  defp notify_reset(%{user: user_mod}, credential_id) when not is_nil(user_mod) do
    Notify.notify_credential(
      user_mod,
      credential_id,
      "password_reset",
      fn -> gettext("Your password was changed and every other session was signed out. If this wasn't you, contact support immediately.") end
    )
  end

  defp notify_reset(_mods, _credential_id), do: :ok
end
