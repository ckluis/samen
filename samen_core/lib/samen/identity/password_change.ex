defmodule Samen.Identity.PasswordChange do
  @moduledoc """
  A signed-in person changes their own password. The current password is asked for, and a current authenticator or
  recovery code too when two-factor is on.

  One transaction under the credential's claim lock (`Samen.Identity.Reauth.locked/3`): the current password is checked
  against the locked row, then the new one is judged (`Samen.Auth.PasswordPolicy`, and it must differ), then the code.
  The write stores the hash with its scheme, ends every OTHER session, and ends the account's unused password-reset
  links, pending two-factor sign-ins and an open change of its address. The session the change was made in stays. A refusal changes nothing, so a
  recovery code is spent only by a change that was made. Second factor, recovery codes and linked providers stay.

  After the commit: the socket notice of the ended sessions (`mods[:on_sessions_revoked]`), the audit row
  `identity.auth.password_changed` and the in-app notice.

  The credential and the session come from the caller's authenticated session, never from a form, and the caller counts
  the attempts. A person without a password (they sign in through an identity provider) gets `:no_password`: they set one
  through the emailed reset link, which proves the mailbox.
  """

  use Gettext, backend: Samen.Gettext

  alias Samen.Auth.Hasher
  alias Samen.Auth.PasswordPolicy
  alias Samen.Auth.SessionRevoke
  alias Samen.Auth.TokenConsume
  alias Samen.Identity.Reauth
  alias Samen.RowSecurity
  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify

  @type refusal :: :no_password | :wrong_password | :weak_password | :same_password | :wrong_code | term()

  @doc """
  Change the password of `credential_id`, asked for in the session `session_id`. `input` holds `:current`, `:new` and
  `:code` (strings; `:code` may be empty when two-factor is off). `mods` is `Samen.Identity.Reauth`'s plus `:session`,
  `:auth_token` and `:user`. `{:ok, proof}`, `proof` being `:password`, `:totp` or `:recovery`.
  """
  @spec run(map(), String.t(), String.t(), %{current: String.t(), new: String.t(), code: String.t()}) ::
          {:ok, Reauth.proof()} | {:error, refusal()}
  def run(mods, credential_id, session_id, %{current: current, new: new, code: code})
      when is_binary(credential_id) and is_binary(session_id) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      change = fn credential ->
        with :ok <- Reauth.password(credential, current),
             :ok <- PasswordPolicy.validate(new),
             :ok <- differs(current, new),
             {:ok, proof} <- second_factor(mods, credential, code),
             {:ok, _} <- write(credential, new),
             digests = SessionRevoke.live_token_digests(mods.session, credential_id, except: session_id),
             :ok <- SessionRevoke.revoke_others(mods.session, credential_id, session_id),
             {:ok, _} <- TokenConsume.revoke_all_unused(mods.auth_token, credential_id, [:password_reset, :totp_pending, :email_change]) do
          {:ok, {proof, digests}}
        end
      end

      with {:ok, {proof, digests}} <- Reauth.locked(mods, credential_id, change) do
        SessionRevoke.notify_revoked(mods, digests)
        Audit.auth_event(mods.repo, event: "auth.password_changed", subject_id: credential_id, actor_id: credential_id)

        Notify.notify_credential(
          mods.user,
          credential_id,
          "password_changed",
          fn -> gettext("Your password was changed and every other session was signed out. If this wasn't you, reset your password from the sign-in page.") end
        )

        {:ok, proof}
      end
    end)
  end

  defp differs(same, same), do: {:error, :same_password}
  defp differs(_current, _new), do: :ok

  defp second_factor(mods, credential, code) do
    case Reauth.asks(credential) do
      :code -> Reauth.code(mods, code)
      _ -> {:ok, :password}
    end
  end

  defp write(credential, new) do
    {hash, scheme} = Hasher.hash(new)

    credential
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:password_hash, hash)
    |> Ash.Changeset.force_change_attribute(:hash_scheme, scheme)
    |> Ash.update()
  end
end
