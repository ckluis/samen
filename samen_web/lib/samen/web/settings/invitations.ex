defmodule Samen.Web.Settings.Invitations do
  @moduledoc """
  The framework TEAM INVITATIONS settings engine (ADR-035 §5 A5; T05) — list /
  create / revoke over the hardened `Identity.Invitation` resource, wrapping
  `Samen.Identity.Invite` (samen_core) with the per-plane PII resolution the
  settings surfaces already run (the `Settings.Reads`/`ApiKeys` precedent).

  ## Masking (INV-1, the T05-owed 3-proof)

  `list/2` resolves each row's vaulted `email` through
  `Samen.Api.PiiResolution` on the caller's plane — tenant plane clear;
  operator-impersonation plane `%Samen.Masked{}` (`••••`), NEVER plaintext,
  NEVER a `vt_*` token. This module never calls `Samen.Vault.reveal/3`
  directly and has no "show plaintext" branch — the guarantee is the same
  chokepoint every other masked list (API keys, notifications, files) proves.
  """
  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Identity.Invite
  alias Samen.Web.Mount
  alias Samen.Web.Reads.Guard

  @type mods :: Invite.mods()

  @doc "Build the `Samen.Identity.Invite.mods()` map for `mount`."
  @spec mods(Mount.t()) :: mods()
  def mods(%Mount{} = mount) do
    %{
      invitation: Mount.resource(mount, Invitation),
      credential: Mount.resource(mount, Credential),
      user: Mount.resource(mount, User),
      membership: Mount.resource(mount, Membership),
      auth_token: Mount.resource(mount, AuthToken),
      user_identity: Mount.resource(mount, UserIdentity),
      session: Mount.resource(mount, Session),
      repo: mount.repo,
      # asked for every send and resend, an operator's included
      allow_address: &Samen.Web.RateLimit.check(:invite_address, :email_bidx, &1)
    }
  end

  @doc """
  What an invitation sent from the organisation of `scope` counts against: per inviter, `invite_inviter` (20 sends per
  hour) and per organisation, `invite_org` (50 sends per hour); both are `Samen.Web.RateLimit` surfaces, tunable with
  `config :samen_web, Samen.Web.RateLimit, limits: %{...}`. A send or a resend that reaches the limit is
  `{:error, :rate_limited}` and nothing is written. The keys are ids, never an address. The third limit, `invite_address` (10 sends per
  hour to one address, from all organisations together, by its blind index), is asked where the address is known (`mods/1`).
  """
  @spec rate_limit(Samen.Scope.t() | map()) :: :ok | {:error, :rate_limited}
  def rate_limit(scope) do
    actor = actor_of(scope)

    with :ok <- Samen.Web.RateLimit.check(:invite_inviter, :user_id, to_string(Map.get(actor, :id))) do
      Samen.Web.RateLimit.check(:invite_org, :org_id, to_string(Map.get(actor, :org_id)))
    end
  end

  @doc """
  Invite `email` at `role` into `scope`'s org. `{:ok, invitation, raw_token}`
  or `{:error, reason}` — see `Samen.Identity.Invite.create/3`.
  """
  @spec create(Mount.t(), Samen.Scope.t() | map(), String.t(), atom() | String.t()) ::
          {:ok, term(), String.t()} | {:error, term()}
  def create(%Mount{} = mount, scope, email, role) when is_binary(email) do
    with :ok <- rate_limit(scope) do
      Guard.write(:settings_invitation_create, scope, fn ->
        Invite.create(mods(mount), scope, %{email: email, role: normalize_role(role)})
      end)
    end
  end

  @doc """
  Send the invitation `invitation_id` again (see `Samen.Identity.Invite.resend/3`); it counts against the same limits as
  a first send. `{:ok, invitation, raw_token}` or `{:error, reason}`.
  """
  @spec resend(Mount.t(), Samen.Scope.t() | map(), String.t()) :: {:ok, term(), String.t()} | {:error, term()}
  def resend(%Mount{} = mount, scope, invitation_id) when is_binary(invitation_id) do
    with :ok <- rate_limit(scope) do
      Guard.write(:settings_invitation_resend, scope, fn -> Invite.resend(mods(mount), scope, invitation_id) end)
    end
  end

  @causes [
    :mail_declared_none,
    :no_mail_service,
    :provider_refused,
    :rate_limited,
    :already_member,
    :suspended_member,
    :already_invited,
    :sent_not_recorded
  ]

  @doc """
  The one message the inviter sees for each cause of an invitation that was not sent: no mail service declared, none
  configured, the provider refused, the rate limit, the address already a member, a suspended member, the address
  already invited, and a send whose mail went out and could not be recorded (`:sent_not_recorded`). `nil` for any other reason (the caller keeps its own copy: a role refusal, an outage).
  """
  @spec cause_message(term()) :: String.t() | nil
  def cause_message(:mail_declared_none),
    do: gettext("%{notice} Add a person with the server command instead. Nothing was sent.", notice: Samen.Delivery.MailDeclaredNone.notice())

  def cause_message(:no_mail_service), do: gettext("No mail service is configured, so the invitation was not sent.")
  def cause_message(:provider_refused), do: gettext("The mail provider refused the message. The invitation was not sent; send it again.")
  def cause_message(:rate_limited), do: gettext("Too many invitations were sent just now. Nothing was sent; try again later.")
  def cause_message(:already_member), do: gettext("That address already belongs to a member of this organisation. Nothing was sent.")

  def cause_message(:suspended_member),
    do: gettext("That person is a suspended member of this organisation; reactivate the membership instead. Nothing was sent.")

  def cause_message(:already_invited), do: gettext("That address already has a pending invitation; use Resend on it. Nothing was sent.")
  def cause_message(:sent_not_recorded),
    do: gettext("The mail was sent but could not be recorded, so the invitation cannot be accepted yet; send it again.")

  def cause_message(_other), do: nil

  @doc "The cause of `reason` as the word a redirect carries (`cause_message/1` names it), or `nil`."
  @spec cause_code(term()) :: String.t() | nil
  def cause_code(reason) when reason in @causes, do: Atom.to_string(reason)
  def cause_code(_reason), do: nil

  @doc "The inverse of `cause_code/1`: the message for a code a redirect carried, `nil` for a code that names no cause."
  @spec code_message(term()) :: String.t() | nil
  def code_message(code) when is_binary(code), do: Enum.find_value(@causes, fn c -> if Atom.to_string(c) == code, do: cause_message(c) end)
  def code_message(_code), do: nil

  @doc """
  List `scope`'s org invitations, newest first, `email` resolved per plane
  (the masking watch-list surface — INV-1). Never the raw email on the
  operator-without-grant plane; never a `vt_*` token.
  """
  @spec list(Mount.t(), Samen.Scope.t() | map()) :: [map()]
  def list(%Mount{} = mount, scope), do: list_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `list/2` (WP6): `{:ok, rows}` or `{:error, :unavailable | :forbidden}`; an outage is not 'No invitations yet.'"
  @spec list_result(Mount.t(), Samen.Scope.t() | map()) :: Guard.result([map()])
  def list_result(%Mount{} = mount, scope), do: Guard.run(:settings_invitations, scope, fn -> fetch_list(mount, scope) end)

  defp fetch_list(mount, scope) do
    Mount.resource(mount, Invitation)
    |> Ash.Query.ensure_selected([
      :id,
      :role,
      :status,
      :email,
      :expires_at,
      :accepted_at,
      :revoked_at,
      :inserted_at,
      :org_id
    ])
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read!(scope: scope)
    |> resolve_pii(mount, scope)
  end

  @doc "Revoke a pending invitation — admin-gated. `{:ok, invitation}` or `{:error, reason}`."
  @spec revoke(Mount.t(), Samen.Scope.t() | map(), String.t()) :: {:ok, term()} | {:error, term()}
  def revoke(%Mount{} = mount, scope, invitation_id) when is_binary(invitation_id) do
    Guard.write(:settings_invitation_revoke, scope, fn -> Invite.revoke(mods(mount), scope, invitation_id) end)
  end

  defp resolve_pii(records, mount, scope) do
    Samen.Api.PiiResolution.resolve(records, Mount.resource(mount, Invitation), actor_of(scope), repo: mount.repo)
  rescue
    e ->
      # Fail-closed (no plaintext downgrade), but not silent: a resolver outage is logged.
      Guard.report(:settings_invitations_resolve_pii, scope, e)
      records
  end

  defp actor_of(%Samen.Scope{actor: actor}), do: actor
  defp actor_of(actor) when is_map(actor), do: actor
  defp actor_of(_), do: %{}

  defp normalize_role(role) when is_atom(role), do: role

  defp normalize_role(role) when is_binary(role) do
    Enum.find(Samen.Scope.Role.all(), :member, fn r -> Atom.to_string(r) == role end)
  end

  defp normalize_role(_), do: :member
end
