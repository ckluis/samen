defmodule Samen.Identity.OidcLink do
  @moduledoc """
  A6 — the OIDC account-linking / JIT-provisioning transaction (ADR-035 §5 A6;
  spec §WS-A A6). The host-agnostic, pure-`ash` core half of the optional OIDC
  module: given the claims an IdP asserted (a `provider` + opaque `provider_uid`
  + the verified email), resolve them to a `Credential` — reusing an existing
  one, LINKING to one the email already owns, or PROVISIONING a fresh account —
  and hand the caller a `credential_id` to mint a session for.

  ## No new samen_core dep (INV-4)

  The assent protocol library + the HTTP/state/nonce dance live in
  `Samen.Web.Auth.Oidc` (samen_web); THIS module never imports assent. It takes
  already-validated claims as plain data and does only Ash writes — so
  `samen_core/mix.exs` stays untouched (ADR-035 §7).

  ## Linkage model (ADR-035 §5 A6)

    * **Returning SSO** — a `UserIdentity` row already binds `(provider,
      provider_uid)` to a Credential → resolve to it, no write. (`:signed_in`)
    * **Link-to-existing** — no such `UserIdentity`, but the IdP-asserted email's
      blind index (§4.1) matches an existing `Credential`, **AND the IdP marked
      that email verified** → create the `UserIdentity` link against THAT
      credential. The email is used ONLY for the bidx equality lookup; no
      plaintext IdP email is persisted. (`:linked`)
    * **JIT provision** — neither exists, the IdP marked the email verified AND the provider opted into signup
      (`signup: true`) → ONE atomic transaction creates `Org` + `Credential`
      (`password_hash: nil` — passwordless/SSO-only; `verified_at` set) + `User` (email **vaulted at write** via the
      `pii_attribute` path) + owner `Membership` + the `UserIdentity` link. Without `signup: true` →
      `{:error, :no_account}` (link-only). A claim whose email is not verified provisions nothing:
      `{:error, :email_unverified}` and no row is written. (`:provisioned`)

  ## Email verification

  A new sign-in takes an address only when the identity provider confirmed it, or the provider is declared
  `trust_email`. Linking to an existing credential and provisioning a new one both need a confirmed claim: `true` or
  the string `"true"`. `false` and `"false"` are unconfirmed, and so is a claim that is absent or null, unless the
  provider is `trust_email: true` (a directory the operator controls, which never sends `email_verified`): there an
  absent or null claim counts as confirmed and an explicit `false` never does. `email_verified?/2` is the one decision.
  An unconfirmed claim with no identity bound answers `{:error, :email_unverified}` before anything depends on whether
  an account holds the address or on `signup`. Returning-SSO is keyed on the stable `(provider, provider_uid)` sub
  (never the email), so it needs no re-check.

  ## Identities bound to an address that is not yet proved

  An account created earlier without a confirmed address keeps signing in through the identity bound to it until the
  address is proved. A proof (`Samen.Identity.Confirm.verify_credential/3`: the mail link, the code, a completed
  `Samen.Identity.Reset`, or a confirmed claim here) retires, in one transaction, every identity bound before it, the
  sessions and pending second-factor sign-ins that have not been completed and, for an account without a password or on a reset, the second factor.
  A confirmed claim on an account with no password and no confirmed address is such a proof: it replaces the earlier
  identity with the new one in one transaction and the result is `:linked`. An account with a password that is not
  confirmed is not linked (`{:error, :email_unconfirmed}`). An identity bound after the address is confirmed is never
  touched.

  ## Unlink lockout guard (ADR-035 §5 A6, §8 red test)

  `unlink/4` refuses to remove the LAST sign-in method: a passwordless credential
  (`password_hash: nil`) with exactly one `UserIdentity` cannot unlink it (that
  would lock the human out). A credential that still has a password, or another
  linked identity, unlinks freely.
  """

  require Ash.Query

  alias Samen.Auth.BlindIndex

  @type provider :: atom() | String.t()

  @type claims :: %{
          required(:provider) => provider(),
          required(:provider_uid) => String.t(),
          required(:email) => String.t(),
          optional(:first_name) => String.t() | nil,
          optional(:last_name) => String.t() | nil,
          optional(:email_verified) => boolean() | String.t() | nil
        }

  @type mods :: %{
          required(:org) => module(),
          required(:credential) => module(),
          required(:user) => module(),
          required(:membership) => module(),
          required(:user_identity) => module(),
          required(:repo) => module(),
          optional(:session) => module(),
          optional(:auth_token) => module(),
          optional(:on_sessions_revoked) => ([String.t()] -> any()),
          optional(:after_claim) => (-> :ok | {:error, term()})
        }

  @doc """
  Resolve the IdP claims to a `Credential`. Returns:

    * `{:ok, %{status: :signed_in | :linked | :provisioned, credential_id: id}}`.
    * `{:error, :no_account}` — no `UserIdentity`, no email match, and the
      provider did not opt into signup (`signup: false`, the default).
    * `{:error, :email_unverified}` — the claim's email is not verified; nothing is written or bound.
    * `{:error, :email_unconfirmed}` — the IdP email names an existing account with a password whose address is not
      confirmed yet (`Samen.Identity.Confirm.required?/1`); nothing is bound to it.
    * `{:error, reason}` — a write/transaction failure (the provision
      transaction rolls back the whole set — no orphan org/credential).

  `opts`: `:signup` (boolean, default `false`) — whether an unknown IdP email
  JIT-provisions a fresh account or is refused (link-only); `:trust_email` (boolean, default `false`) — whether an
  absent `email_verified` claim counts as verified (see "Email verification").
  """
  @spec link_or_provision(claims(), mods(), keyword()) :: {:ok, map()} | {:error, term()}
  def link_or_provision(%{} = claims, %{} = mods, opts \\ []) do
    provider = normalize_provider(Map.fetch!(claims, :provider))
    provider_uid = Map.fetch!(claims, :provider_uid)
    verified? = email_verified?(claims, Keyword.get(opts, :trust_email, false))
    signup? = Keyword.get(opts, :signup, false)

    with {:ok, bidx} <- BlindIndex.compute(Map.fetch!(claims, :email)) do
      case find_user_identity(mods, provider, provider_uid) do
        [ui | _] ->
          # Returning SSO — keyed on the STABLE `(provider, provider_uid)` sub,
          # NOT the email. The link exists already, so the email is not re-checked here.
          {:ok, %{status: :signed_in, credential_id: ui.credential_id}}

        [] when not verified? ->
          # An address a provider did not confirm is answered one way, whether or not an account holds it and
          # whether or not the provider may sign people up.
          {:error, :email_unverified}

        [] ->
          case find_credential_by_bidx(mods, bidx) do
            [credential | _] -> link_to_credential(mods, credential, provider, provider_uid)
            [] when signup? -> provision(mods, claims, bidx, provider, provider_uid)
            [] -> {:error, :no_account}
          end
      end
    end
  end

  # Link-to-existing binds an IdP `sub` to a credential on email equality, so it needs an email the IdP verified
  # (the caller has checked that).
  defp link_to_credential(mods, credential, provider, provider_uid) do
    cond do
      # An account with a password whose address is not confirmed yet has no session until it is, so
      # nothing is bound to it: the IdP link waits until the account is confirmed.
      Samen.Identity.Confirm.required?(credential) ->
        {:error, :email_unconfirmed}

      # An account with no password whose address was never confirmed: the verified claim proves the address
      # (retiring what was attached before) and binds the new identity, in one transaction.
      is_nil(credential.verified_at) ->
        prove_and_link(mods, credential.id, provider, provider_uid)

      true ->
        link_existing(mods, credential.id, provider, provider_uid)
    end
  end

  defp prove_and_link(mods, credential_id, provider, provider_uid) do
    with :ok <- Samen.Identity.Confirm.require_proof_mods(mods),
         {:ok, proof} <-
           transaction(mods, fn ->
             with {:ok, proof} <- Samen.Identity.Confirm.prove(mods, credential_id),
                  {:ok, _ui} <- create_user_identity(mods, credential_id, provider, provider_uid) do
               {:ok, proof}
             end
           end) do
      Samen.Identity.Confirm.finish_proof(mods, credential_id, proof, [])
      {:ok, %{status: :linked, credential_id: credential_id}}
    end
  end

  defp transaction(mods, fun) do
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
  Run `fun` inside a transaction only while the identity `(provider, provider_uid)` still exists: the row is read
  with a share lock, so the retirement of an identity (which destroys it) waits for `fun` to finish, and `fun` runs
  only on a row the retirement has not removed. The credential's row is locked first: a proof of the address locks the credential and
  then removes identities, so the other order could leave the two waiting for each other. `{:error, :identity_gone}` when it is gone; otherwise `fun`'s result.
  """
  @spec with_live_identity(mods(), provider(), String.t(), (-> term())) :: {:ok, term()} | {:error, term()}
  def with_live_identity(mods, provider, provider_uid, fun) when is_function(fun, 0) do
    provider = normalize_provider(provider)

    transaction(mods, fn ->
      with [%{credential_id: credential_id} | _] <- find_user_identity(mods, provider, provider_uid), do: share_credential(mods, credential_id)

      case find_user_identity(mods, provider, provider_uid, lock: "FOR SHARE") do
        [] -> {:error, :identity_gone}
        [_ui | _] -> {:ok, fun.()}
      end
    end)
  end

  defp share_credential(mods, credential_id) do
    mods.credential
    |> Ash.Query.filter(id == ^credential_id)
    |> Ash.Query.select([:id])
    |> Ash.Query.lock("FOR SHARE")
    |> Ash.read!(authorize?: false)
  end

  @doc """
  Unlink an IdP identity from a credential (A6 unlink). Refuses (`{:error,
  :would_lockout}`) when it is the credential's LAST sign-in method — a
  passwordless credential with no other linked identity. Otherwise deletes the
  `UserIdentity` row and returns `:ok`. An unknown link is `{:error, :not_found}`.
  """
  @spec unlink(mods(), String.t(), provider(), String.t()) ::
          :ok | {:error, :would_lockout | :not_found | term()}
  def unlink(%{} = mods, credential_id, provider, provider_uid)
      when is_binary(credential_id) do
    provider = normalize_provider(provider)

    case find_user_identity(mods, provider, provider_uid) do
      [%{credential_id: ^credential_id} = ui | _] ->
        if last_sign_in_method?(mods, credential_id, ui.id) do
          {:error, :would_lockout}
        else
          Ash.destroy(ui, authorize?: false)
        end

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Remove every identity bound to `credential_id`; called by `Samen.Identity.Confirm.prove/3` when an address is
  proved. `mods` carries `:user_identity`. Returns `{:ok, removed_count}`.
  """
  @spec remove_identities(map(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def remove_identities(%{user_identity: user_identity}, credential_id) when is_binary(credential_id) do
    result =
      user_identity
      |> Ash.Query.filter(credential_id == ^credential_id)
      |> Ash.bulk_destroy(:destroy, %{}, authorize?: false, return_records?: true, return_errors?: true, strategy: :stream)

    case result do
      %Ash.BulkResult{status: :success, records: records} -> {:ok, length(records || [])}
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  # -- lookups -----------------------------------------------------------------

  defp find_user_identity(mods, provider, provider_uid, opts \\ []) do
    mods.user_identity
    |> Ash.Query.filter(provider == ^provider and provider_uid == ^provider_uid)
    |> Ash.Query.limit(1)
    |> then(fn query -> if lock = opts[:lock], do: Ash.Query.lock(query, lock), else: query end)
    # authz-scope: pre-auth OIDC lookup keyed on the unique (provider, provider_uid) pair (<=1 row)
    |> Ash.read!(authorize?: false)
  end

  defp find_credential_by_bidx(mods, bidx) do
    mods.credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :password_hash, :verified_at])
    |> Ash.Query.limit(1)
    # authz-scope: pre-auth boot-path credential lookup keyed on the unique email blind index (<=1 row)
    |> Ash.read!(authorize?: false)
  end

  # Is `exclude_id` the ONLY thing keeping this credential reachable? True when
  # the credential is passwordless AND has no OTHER linked identity.
  defp last_sign_in_method?(mods, credential_id, exclude_id) do
    passwordless? =
      mods.credential
      |> Ash.Query.filter(id == ^credential_id)
      |> Ash.Query.ensure_selected([:password_hash])
      |> Ash.Query.limit(1)
      |> Ash.read!(authorize?: false)
      |> case do
        [%{password_hash: nil} | _] -> true
        _ -> false
      end

    other_identity? =
      mods.user_identity
      |> Ash.Query.filter(credential_id == ^credential_id and id != ^exclude_id)
      |> Ash.Query.limit(1)
      |> Ash.read!(authorize?: false)
      |> case do
        [] -> false
        _ -> true
      end

    passwordless? and not other_identity?
  end

  # -- writes ------------------------------------------------------------------

  defp link_existing(mods, credential_id, provider, provider_uid) do
    case create_user_identity(mods, credential_id, provider, provider_uid) do
      {:ok, _ui} -> {:ok, %{status: :linked, credential_id: credential_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp provision(mods, claims, bidx, provider, provider_uid) do
    result =
      mods.repo.transaction(fn ->
        with {:ok, org} <- create_org(mods, claims),
             {:ok, credential} <- create_sso_credential(mods, bidx),
             {:ok, user} <- create_user(mods, org, credential, claims),
             {:ok, _membership} <- create_owner_membership(mods, org, user),
             {:ok, _ui} <- create_user_identity(mods, credential.id, provider, provider_uid) do
          %{status: :provisioned, credential_id: credential.id}
        else
          {:error, reason} -> mods.repo.rollback(reason)
        end
      end)

    case result do
      {:ok, provisioned} -> {:ok, provisioned}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_org(mods, claims) do
    mods.org
    |> Ash.Changeset.for_create(:create, %{name: org_name(claims)}, authorize?: false)
    |> Ash.create()
  end

  # SSO-only credential: `password_hash: nil` (passwordless — password sign-in
  # simply fails for it, ADR-035 §5 A6/§4.4). It is provisioned only off a
  # verified IdP email, so `verified_at` is set. `email_bidx`/`verified_at` are
  # private credential-class columns → `force_change_attribute` (the Register precedent).
  defp create_sso_credential(mods, bidx) do
    verified_at = DateTime.utc_now()

    mods.credential
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
    |> Ash.Changeset.force_change_attribute(:password_hash, nil)
    |> Ash.Changeset.force_change_attribute(:hash_scheme, nil)
    |> Ash.Changeset.force_change_attribute(:verified_at, verified_at)
    |> Ash.create()
  end

  defp create_user(mods, org, credential, claims) do
    mods.user
    |> Ash.Changeset.for_create(
      :create,
      %{
        org_id: org.id,
        handle: user_handle(claims),
        full_name: %Samen.Type.FullName{
          first: Map.get(claims, :first_name),
          last: Map.get(claims, :last_name)
        },
        emails: [%{label: "primary", address: Map.fetch!(claims, :email)}]
      },
      authorize?: false
    )
    |> Ash.Changeset.force_change_attribute(:credential_id, credential.id)
    |> Ash.create()
  end

  defp create_owner_membership(mods, org, user) do
    mods.membership
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org.id, user_id: user.id, role: :owner},
      authorize?: false
    )
    |> Ash.create()
  end

  # Every UserIdentity column is private (credential-class, ADR-035 §3.1 — the
  # ApiKey `token_digest` precedent): set via `force_change_attribute`, never a
  # public create input.
  defp create_user_identity(mods, credential_id, provider, provider_uid) do
    mods.user_identity
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:provider, provider)
    |> Ash.Changeset.force_change_attribute(:provider_uid, provider_uid)
    |> Ash.Changeset.force_change_attribute(:linked_at, DateTime.utc_now())
    |> Ash.create()
  end

  # -- helpers -----------------------------------------------------------------

  # The `UserIdentity.provider` column is a bounded `:atom` (the Membership
  # `role` precedent) — store + filter with the atom, never a string.
  defp normalize_provider(p) when is_atom(p), do: p
  defp normalize_provider(p) when is_binary(p), do: String.to_existing_atom(p)

  # The one email-verification decision. A truthy `email_verified` claim — the OIDC boolean `true`, or the string
  # `"true"` some providers emit — is verified. `false`, `"false"` and `nil` are unverified; an ABSENT claim is
  # unverified unless the provider is declared `trust_email: true`.
  defp email_verified?(%{} = claims, trust_email?) do
    case Map.fetch(claims, :email_verified) do
      {:ok, true} -> true
      {:ok, "true"} -> true
      # not asserted (an absent claim, or one the provider left null)
      {:ok, nil} -> trust_email? == true
      :error -> trust_email? == true
      _ -> false
    end
  end

  # A JIT-provisioned SSO account gets a sane default org name (the human renames
  # it in onboarding, A8). Derived from the name claim, else a generic label —
  # never the email (no PII in the org name).
  defp org_name(claims) do
    case user_handle(claims) do
      nil -> "My workspace"
      handle -> "#{handle}'s workspace"
    end
  end

  defp user_handle(claims) do
    [Map.get(claims, :first_name), Map.get(claims, :last_name)]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join(" ")
    |> case do
      "" -> nil
      handle -> handle
    end
  end
end
