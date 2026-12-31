defmodule Samen.Identity.Invite do
  @moduledoc """
  A5 — team invitations (ADR-035 §5 A5; spec §WS-A A5). Invite-by-email with
  role selection on the EXISTING `Identity.Invitation` resource, hardened
  (T05) to `token_digest`/`email_bidx` (§4.2/§4.1).

  ## Lifecycle

  `sending -> pending -> accepted | revoked | expired`, and `sending -> send_failed`. A row is made `sending`: the
  token exists, the mail is not yet answered, and `accept/3` and `preview/2` match only `pending`, so no row whose mail
  was not sent can be accepted, whatever happens to the process between the write and the answer. The row becomes
  `pending` (and `invite_sent` is audited) in one transaction once the send returned `{:ok, _}`; a send that is refused or
  fails makes it `send_failed` and audits `invite_send_failed cause=<cause>` (ids only). A process that dies inside the send
  leaves `sending`: the inviter sees an invitation that was not sent, and resends it. The order (row first, then the
  send, then the state) is the one that keeps both failures safe: a row written after the send could be lost with its
  mail already out; a `pending` row written before it would be acceptable with no mail sent.

  ## Create

  `create/3` runs through the resource's REAL actor-gated `:create` action (OrgScope + Verified + the rank-ceiling
  `RoleAtLeast(:admin)`/`ManageRole` pair, `Samen.Scopes.Identity.Blueprint.define_invitation/5`), in one transaction
  with the refusals that read the address: a person already in the organisation (`:already_member`), a suspended member
  (`:suspended_member`: reactivate the membership instead; nothing reactivates a suspended one by invitation; a removed
  person, `Samen.Identity.Members`, is invited like anybody else and the accept reactivates the membership) and an address already
  invited (`:already_invited`). The policy answers first, so a person who may not invite learns nothing of the address,
  and a refused create leaves no row. The causes of a send that did not happen are `:mail_declared_none` (the
  deployment declares that it sends no mail, `Samen.Delivery.MailDeclaredNone`), `:no_mail_service` (no provider
  configured) and `:provider_refused`. `resend/3` makes a new row for the address of an invitation and, when its send is
  answered, ends every earlier live token of that address in the organisation (`revoked`) in the same transaction as the
  new row becoming pending; a resend that fails leaves the earlier token live.

  ## Accept

  `preview/2` (non-mutating) says which case the token is in: `:new` (no account for the address), `:confirmed`
  (an account whose address is confirmed) or `:unconfirmed` (an account whose `verified_at` is empty, with or without a
  password). `accept/3` is the ONE atomic single-use transition, in ONE transaction with the membership, under the
  credential's claim lock (`Samen.Identity.Confirm.lock_claim/2`: two joins of one credential into one organisation
  write one membership):

    * `:new` — the account is created confirmed, with the password the person set (the token was mailed to the
      address: possession is the proof);
    * `:confirmed` — the membership is added; password, identities and sessions are unchanged;
    * `:unconfirmed` — a NEW password is required and the accept runs the reset path's own change
      (`Samen.Identity.Reset.change_password_in_transaction/3`): the password is replaced, the address is proved, every
      identity bound before is retired, every session and pending sign-in of the credential is revoked; then the
      membership is added. The earlier password never signs in again. The proof needs the identity resources
      (`:auth_token`, `:user_identity`, `:session`) in `mods`; without them the accept is `{:error,
      :identity_mods_missing}` and writes nothing.

  An accept of a suspended member's token is `{:error, :suspended_member}` and nothing changes; `preview/2` answers the same when the link is opened. A send whose mail went out and could not be recorded is `{:error, :sent_not_recorded}`: the row stays `sending` and can be sent again. The profile written for
  an account that exists lists the registered address (`emails`, through the governed PII write path), so auth mail
  resolves for the person in the new organisation (`Samen.Identity.MailRecipient`).

  `revoke/3` is the admin-gated `pending -> revoked` cancel, org-scoped via
  `scope:` (the SAME read that lands `{:error, :not_found}` for a
  cross-org/foreign invitation id — no existence oracle across orgs).

  The rate limit of invitations (per organisation and per inviter) is kept by the web layer
  (`Samen.Web.Settings.Invitations`), which owns the limiter.
  """

  use Gettext, backend: Samen.Gettext

  alias Samen.Auth.Hasher
  alias Samen.Auth.BlindIndex
  alias Samen.Auth.PasswordPolicy
  alias Samen.Auth.TokenMint
  alias Samen.Delivery.AuthMailer
  alias Samen.Delivery.MailDeclaredNone
  alias Samen.Identity.Confirm
  alias Samen.Identity.MailRecipient
  alias Samen.Identity.Members
  alias Samen.Identity.Reset
  alias Samen.RowSecurity
  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify

  require Ash.Query
  require Logger

  @invite_ttl_seconds 14 * 24 * 60 * 60

  @doc "How long an invitation stays acceptable, in seconds (14 days): the expiry every `Invitation` create sets."
  @spec ttl_seconds() :: pos_integer()
  def ttl_seconds, do: @invite_ttl_seconds

  @type mods :: %{
          required(:invitation) => module(),
          required(:credential) => module(),
          required(:user) => module(),
          required(:membership) => module(),
          required(:repo) => module(),
          optional(:auth_token) => module(),
          optional(:user_identity) => module(),
          optional(:session) => module(),
          optional(:on_sessions_revoked) => ([String.t()] -> any()),
          optional(:allow_address) => (String.t() -> :ok | {:error, term()})
        }

  # ---------------------------------------------------------------------------
  # Create — invite-by-email with role selection.
  # ---------------------------------------------------------------------------

  # The one advisory lock of an account's owner invitations (taken after the address lock, in every transaction).
  @account_lock "operator-owner"

  @live ["pending", "sending"]
  @resendable ["pending", "sending", "send_failed"]

  @type create_error ::
          :mail_declared_none
          | :no_mail_service
          | :provider_refused
          | :already_member
          | :suspended_member
          | :already_invited
          | :sent_not_recorded
          | :unavailable
          | term()

  @doc """
  Invite `attrs[:email]` into `scope`'s org at `attrs[:role]` (default
  `:member`). `scope` is the INVITER's actor scope — the `Invitation.:create`
  policy (OrgScope + Verified + RoleAtLeast(:admin) + ManageRole) runs for
  REAL under it. Returns `{:ok, invitation, raw_token}` (the invitation is `pending`: its mail was sent; the raw token
  is handed back ONCE — never persisted; embedded in the invite email `AuthMailer` dispatches through the fail-honest
  Delivery chokepoint) or `{:error, reason}`: a policy refusal, or one of `t:create_error/0` (see the moduledoc).
  """
  @spec create(mods(), Samen.Scope.t() | map(), map()) ::
          {:ok, term(), String.t()} | {:error, create_error()}
  def create(%{} = mods, scope, %{} = attrs) do
    RowSecurity.with_org(scope_org_id(scope), fn ->
      email = Map.fetch!(attrs, :email)

      if MailDeclaredNone.declared?() do
        {:error, :mail_declared_none}
      else
        issue(mods, scope, email, Map.get(attrs, :role, :member), supersede?: false)
      end
    end)
  end

  @doc """
  The operator's owner invitation: invite `email` as the OWNER of the account `org_id`, which the operator's organisation
  opened and nobody has joined. `scope` is the OPERATOR person's scope (its `actor.id` is the inviter of record, the
  `actor_id` of the audit rows; its `actor.org_id` is the operator's organisation). The role is owner by operator
  authority: the `:create_for_account` action sets it and refuses the write unless the console vouched for the operator
  write role (`context.samen_operator_write`, set here: the caller has checked `Samen.Web.Operator.Authz.write_role?/1`)
  and `Samen.Policy.OperatorAccountTarget` holds (the account is filed under the operator and has no membership of any
  status). The rank ceiling of `create/3` is not applied, because no actor out-ranks an owner.

  An account has ONE live owner invitation. The create takes the account's advisory lock (after the address lock, in
  the create and in the settle), so two owner invitations of one account run one after the other; when the send is
  answered, every earlier live invitation of the account (`pending`, `sending` or `send_failed`, whatever its address) is
  revoked and audited, so an account whose send failed, or whose owner mistyped the address, is invited again with this
  same function.

  Everything after the row is the merged flow: the address proof at accept, `pending` only after an answered send, the
  `invite_sent` audit row in the transaction that settles it (its detail names the account),
  `{:error, :mail_declared_none}` where no mail is sent. Returns as `create/3`.
  """
  @spec create_for_account(map(), Samen.Scope.t() | map(), String.t(), String.t()) ::
          {:ok, term(), String.t()} | {:error, create_error()}
  def create_for_account(%{} = mods, scope, org_id, email) when is_binary(org_id) and is_binary(email) do
    RowSecurity.with_org(org_id, fn ->
      if MailDeclaredNone.declared?() do
        {:error, :mail_declared_none}
      else
        # The write is made as an actor OF THE ACCOUNT (a row is created only in the acting organisation: `OrgIdPinned`),
        # carrying the operator person's id (the inviter of record) and the operator's organisation in the context.
        account_scope = account_scope(scope, org_id)

        issue(mods, account_scope, email, :owner,
          supersede?: true,
          org_id: org_id,
          operator_org_id: scope_org_id(scope),
          action: :create_for_account,
          audit_detail: "operator account=#{org_id} role=owner"
        )
      end
    end)
  end

  defp account_scope(%Samen.Scope{actor: actor} = scope, org_id) when is_map(actor),
    do: %{scope | actor: Map.put(actor, :org_id, org_id)}

  defp account_scope(%{} = actor, org_id), do: %Samen.Scope{actor: Map.put(actor, :org_id, org_id)}

  defp for_create_invitation(resource, org_id, role, email, scope, opts) do
    case Keyword.get(opts, :action, :create) do
      :create ->
        Ash.Changeset.for_create(resource, :create, %{org_id: org_id, role: role, email: [email]}, scope: scope)

      :create_for_account ->
        Ash.Changeset.for_create(resource, :create_for_account, %{org_id: org_id, email: [email]},
          scope: scope,
          context: %{samen_operator_write: true, samen_operator_org_id: Keyword.fetch!(opts, :operator_org_id)}
        )
    end
  end

  @doc """
  Send the invitation `invitation_id` of `scope`'s organisation again: a new row and token for the same address and
  role, and, when its send is answered, every earlier live token of the address in the organisation is revoked. `{:error,
  :not_found}` for an id that is not an invitation of this organisation that can be sent again (one outcome, no
  existence oracle); otherwise as `create/3`.
  """
  @spec resend(mods(), Samen.Scope.t() | map(), String.t()) :: {:ok, term(), String.t()} | {:error, create_error()}
  def resend(%{} = mods, scope, invitation_id) when is_binary(invitation_id) do
    RowSecurity.with_org(scope_org_id(scope), fn ->
      with false <- MailDeclaredNone.declared?(),
           [invitation | _] <- find_resendable(mods, scope, invitation_id),
           {:ok, email} <- reveal_invitation_email(mods, invitation) do
        issue(mods, scope, email, invitation.role, supersede?: true)
      else
        true -> {:error, :mail_declared_none}
        _ -> {:error, :not_found}
      end
    end)
  end

  defp find_resendable(mods, scope, invitation_id) do
    mods.invitation
    |> Ash.Query.filter(id == ^invitation_id and status in ^@resendable)
    |> Ash.Query.ensure_selected([:id, :org_id, :role, :status, :email])
    |> Ash.Query.limit(1)
    |> Ash.read!(scope: scope)
  end

  defp issue(mods, scope, email, role, opts) do
    org_id = Keyword.get(opts, :org_id) || scope_org_id(scope)

    with {:ok, bidx} <- BlindIndex.compute(email),
         :ok <- allow_address(mods, bidx),
         raw_token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false),
         {:ok, invitation} <- insert_unsent(mods, scope, email, bidx, role, raw_token, opts) do
      # Pass the KNOWN, already-resolved org_id (the SAME value written to the row), NOT `invitation.org_id` — a core
      # column (`Samen.Transformers.CoreAttributes`) that is `%Ash.NotLoaded{}` on the freshly-created struct and would
      # crash `String.Chars` in the delivery log line (F2/T111).
      case dispatch(mods, invitation, raw_token, org_id) do
        :ok -> settle_sent(mods, scope, invitation, bidx, raw_token, opts)
        {:error, cause} -> settle_failed(mods, scope, invitation, cause)
      end
    end
  end

  # The limit of mails to one address, whichever organization invites it: `mods[:allow_address]` is asked with the address's blind index and
  # answers `:ok` or `{:error, cause}`. The web layer keeps the count (`Samen.Web.Settings.Invitations.mods/1`).
  defp allow_address(mods, bidx) do
    case Map.get(mods, :allow_address) do
      fun when is_function(fun, 1) -> fun.(bidx)
      _none -> :ok
    end
  end

  # The row is written `sending`, with the refusals that read the address, in ONE transaction: the policy of the create
  # answers first, and a refusal leaves no row.
  defp insert_unsent(mods, scope, email, bidx, role, raw_token, opts) do
    org_id = Keyword.get(opts, :org_id) || scope_org_id(scope)

    mods.repo.transaction(fn ->
      # Two creates for one address in one organisation run one after the other: the second sees the first's row.
      lock_invite(mods, org_id, bidx)
      if Keyword.get(opts, :action) == :create_for_account, do: lock_invite(mods, org_id, @account_lock)
      run_hook(mods, :after_invite_lock)

      created =
        mods.invitation
        |> for_create_invitation(org_id, role, email, scope, opts)
        |> Ash.Changeset.force_change_attribute(:token_digest, TokenMint.digest(raw_token))
        |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
        |> Ash.Changeset.force_change_attribute(:status, "sending")
        |> Ash.create(scope: scope)

      with {:ok, invitation} <- created,
           :ok <- check_address(mods, org_id, bidx, invitation.id, opts) do
        invitation
      else
        {:error, reason} -> mods.repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, invitation} -> {:ok, invitation}
      # Ash rolls its own (nested) transaction back with the changeset it was running: the error it carries
      {:error, %Ash.Changeset{errors: errors}} -> {:error, Ash.Error.to_error_class(errors)}
      {:error, reason} -> {:error, reason}
    end
  end

  # The one lock of an address in an organisation: a create takes it before it checks and writes, a settle takes it
  # before any row (always in this order: this lock, then rows; an accept never takes it).
  defp lock_invite(mods, org_id, bidx) do
    {:ok, _} = mods.repo.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 1))", ["#{org_id}:#{bidx}"])
    :ok
  end

  # TEST-ONLY seams (like `Confirm.lock_claim/2`'s): `mods[key]`, a zero-arity function, runs at that point.
  defp run_hook(mods, key) do
    case Map.get(mods, key) do
      fun when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  defp check_address(mods, org_id, bidx, new_id, opts) do
    case membership_state(mods, bidx, org_id) do
      :none ->
        if Keyword.fetch!(opts, :supersede?) or not live_invitation?(mods, org_id, bidx, new_id),
          do: :ok,
          else: {:error, :already_invited}

      :active ->
        {:error, :already_member}

      :suspended ->
        {:error, :suspended_member}
    end
  end

  # What the credential of `bidx` holds in `org_id`: `:none` (a removed membership included: the person may be invited
  # again), `:active`, or `:suspended` (a membership with any other status).
  defp membership_state(mods, bidx, org_id) do
    case find_credential(mods, bidx) do
      [%{id: credential_id}] -> user_state(mods, credential_id, org_id)
      [] -> :none
    end
  end

  defp user_state(mods, credential_id, org_id) do
    case find_user(mods, credential_id, org_id) do
      [user | _] -> membership_status(find_membership(mods, user.id, org_id))
      [] -> :none
    end
  end

  defp membership_status([]), do: :none

  defp membership_status([%{status: status} | _]) do
    case Members.standing(status) do
      :removed -> :none
      standing -> standing
    end
  end

  defp live_invitation?(mods, org_id, bidx, except_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    mods.invitation
    |> Ash.Query.filter(
      org_id == ^org_id and email_bidx == ^bidx and status in ^@live and expires_at > ^now and id != ^except_id
    )
    |> Ash.Query.ensure_selected([:id])
    |> Ash.Query.limit(1)
    # authz-scope: the inviter's own organisation (the create policy has passed), keyed on the address blind index
    |> Ash.read!(authorize?: false)
    |> Kernel.!=([])
  end

  defp dispatch(mods, invitation, raw_token, org_id) do
    case AuthMailer.dispatch(:invite,
           invitation_id: invitation.id,
           org_id: org_id,
           raw_token: raw_token,
           mods: mods
         ) do
      {:ok, _receipt} -> :ok
      {:error, reason} -> {:error, cause(reason)}
    end
  rescue
    e ->
      # A dispatch failure is a FAILURE, never faked to success (ADR-014's fail-honest invariant, applied caller-side).
      # The exception's module only: its message could carry the link.
      Logger.error("[Invite] invite email dispatch RAISED for invitation_id=#{invitation.id}: #{inspect(e.__struct__)}")

      {:error, :provider_refused}
  end

  defp cause(:adapter_unconfigured), do: :no_mail_service
  defp cause(:not_configured), do: :no_mail_service
  defp cause(_other), do: :provider_refused

  # The send was answered `{:ok, _}`: the row is pending, the older live tokens of the address are revoked and
  # `invite_sent` is audited, all or nothing.
  defp settle_sent(mods, scope, invitation, bidx, raw_token, opts) do
    org_id = Keyword.get(opts, :org_id) || scope_org_id(scope)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    result =
      try do
        mods.repo.transaction(fn ->
          lock_invite(mods, org_id, bidx)
          if Keyword.get(opts, :action) == :create_for_account, do: lock_invite(mods, org_id, @account_lock)
          run_hook(mods, :after_settle_lock)

          with :ok <- set_status(mods, invitation.id, "sending", "pending", %{}),
               :ok <- if(Keyword.fetch!(opts, :supersede?), do: supersede(mods, scope, org_id, supersede_key(opts, bidx), invitation.id, now), else: :ok),
               {:ok, _audit} <-
                 Audit.auth_event(mods.repo,
                   event: "invite_sent",
                   subject_id: invitation.id,
                   actor_id: actor_id(scope),
                   detail: Keyword.get(opts, :audit_detail)
                 ) do
            :ok
          else
            {:error, reason} -> mods.repo.rollback(reason)
          end
        end)
      rescue
        # a settle that raises is rolled back like one that fails: the mail went out and was not recorded
        e ->
          Logger.error("[Invite] settle of invitation_id=#{invitation.id} RAISED: #{inspect(e.__struct__)}")
          {:error, :raised}
      end

    case result do
      {:ok, :ok} ->
        {:ok, %{invitation | status: "pending"}, raw_token}

      # The mail went out and the row could not be settled: it stays `sending` (never acceptable), and says so.
      {:error, _reason} ->
        {:error, :sent_not_recorded}
    end
  end

  defp settle_failed(mods, scope, invitation, cause) do
    _ =
      mods.repo.transaction(fn ->
        with :ok <- set_status(mods, invitation.id, "sending", "send_failed", %{}),
             {:ok, _audit} <-
               Audit.auth_event(mods.repo,
                 event: "invite_send_failed",
                 subject_id: invitation.id,
                 actor_id: actor_id(scope),
                 detail: "cause=#{cause}"
               ) do
          :ok
        else
          {:error, reason} -> mods.repo.rollback(reason)
        end
      end)

    {:error, cause}
  end

  # `from` to `to` for the one row, only while it still has `from`: the row is read under `FOR UPDATE` and the write
  # follows in the same transaction, so an accept or a resend that changed it is either finished before the read (the
  # row no longer has `from`: nothing is written) or waits for this write. The settle is never an overwrite.
  defp set_status(mods, id, from, to, extra) do
    run_hook(mods, :before_status_write)

    mods.invitation
    |> Ash.Query.filter(id == ^id and status == ^from)
    |> Ash.Query.lock(:for_update)
    |> Ash.Query.ensure_selected([:id, :status])
    |> Ash.Query.limit(1)
    # authz-scope: a system transition of the row this call just wrote, keyed on its id (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [row] ->
        run_hook(mods, :after_status_read)

        changeset =
          Enum.reduce(Map.put(extra, :status, to), Ash.Changeset.for_update(row, :update, %{}, authorize?: false), fn {k, v}, cs ->
            Ash.Changeset.force_change_attribute(cs, k, v)
          end)

        case Ash.update(changeset) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      [] ->
        {:error, :not_found}
    end
  end

  # The invitations a new one replaces: those of the same address, or (the operator's owner invitation) every live
  # invitation of the account.
  defp supersede_key(opts, bidx), do: if(Keyword.get(opts, :action) == :create_for_account, do: :account, else: bidx)

  defp supersede(mods, scope, org_id, key, new_id, now) do
    older =
      mods.invitation
      |> then(fn query ->
        case key do
          :account -> Ash.Query.filter(query, org_id == ^org_id and status in ^@resendable and id != ^new_id)
          bidx -> Ash.Query.filter(query, org_id == ^org_id and email_bidx == ^bidx and status in ^@resendable and id != ^new_id)
        end
      end)
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.ensure_selected([:id, :status])
      # authz-scope: the inviter's own organisation (the create policy has passed), keyed on the address blind index
      |> Ash.read!(authorize?: false)

    Enum.reduce_while(older, :ok, fn row, :ok ->
      case set_older_revoked(mods, row, now) do
        :revoked ->
          case Audit.auth_event(mods.repo,
                 event: "invite_revoked",
                 subject_id: row.id,
                 actor_id: actor_id(scope),
                 detail: "superseded_by=#{new_id}"
               ) do
            {:ok, _audit} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        # a row that stopped being resendable between the read and the write (an accept won) is left as it is
        :left -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Withdraw every invitation of `org_id` for the addresses `bidxs` (blind indexes) that could still be accepted or sent
  again, and audit each (`opts[:actor_id]`, `opts[:detail]`). Call it inside a transaction: it takes the address lock of
  each address, as a create and a settle do, then the rows. `{:ok, count}`.
  """
  @spec withdraw(map(), String.t(), [String.t()], keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def withdraw(mods, org_id, bidxs, opts) when is_binary(org_id) do
    RowSecurity.with_org(org_id, fn ->
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      bidxs = bidxs |> Enum.uniq() |> Enum.sort()
      Enum.each(bidxs, &lock_invite(mods, org_id, &1))

      mods.invitation
      |> Ash.Query.filter(org_id == ^org_id and email_bidx in ^bidxs and status in ^@resendable)
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.ensure_selected([:id, :status])
      # authz-scope: the invitations of one organisation, keyed on the address blind index
      |> Ash.read!(authorize?: false)
      |> Enum.reduce_while({:ok, 0}, fn row, {:ok, n} ->
        with :revoked <- set_older_revoked(mods, row, now),
             {:ok, _audit} <-
               Audit.auth_event(mods.repo,
                 event: "invite_revoked",
                 subject_id: row.id,
                 actor_id: Keyword.get(opts, :actor_id),
                 detail: Keyword.get(opts, :detail)
               ) do
          {:cont, {:ok, n + 1}}
        else
          :left -> {:cont, {:ok, n}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end)
  end

  @doc """
  The blind indexes of the addresses the user row `user` holds, resolved on the tenant plane of its own organisation. For
  a person without a framework credential; `[]` when none can be read.
  """
  @spec address_indexes(map(), map()) :: [String.t()]
  def address_indexes(mods, %{org_id: org_id} = user) do
    actor = %{id: "members:#{user.id}", org_id: org_id, role: :member, kind: :tenant, plane: :tenant}

    case Samen.Api.PiiResolution.resolve([user], mods.user, actor, repo: mods.repo) do
      [%{emails: emails}] ->
        for address <- MailRecipient.addresses(emails), {:ok, bidx} <- [BlindIndex.compute(address)], do: bidx

      _ ->
        []
    end
  end

  # The older row is read again under `FOR UPDATE` and revoked only while it is still resendable: a row an accept made
  # `accepted` in the meantime is left as it is.
  defp set_older_revoked(mods, row, now) do
    run_hook(mods, :before_status_write)

    mods.invitation
    |> Ash.Query.filter(id == ^row.id and status in ^@resendable)
    |> Ash.Query.lock(:for_update)
    |> Ash.Query.ensure_selected([:id, :status])
    |> Ash.Query.limit(1)
    # authz-scope: a system transition of a row of the inviter's organisation, keyed on its id (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [locked] ->
        locked
        |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:status, "revoked")
        |> Ash.Changeset.force_change_attribute(:revoked_at, now)
        |> Ash.update()
        |> case do
          {:ok, _} -> :revoked
          {:error, reason} -> {:error, reason}
        end

      [] ->
        :left
    end
  end

  # ---------------------------------------------------------------------------
  # Preview — non-mutating: is this token good, and which case is it?
  # ---------------------------------------------------------------------------

  @doc """
  Non-mutating check of a raw invite token: `{:ok, %{invitation:, needs_registration?:, case:}}` when `pending` and
  unexpired (`case` is `:new`, `:confirmed` or `:unconfirmed`, see the moduledoc; `needs_registration?` is true when the
  accept needs a password: `:new` and `:unconfirmed`), else `{:error, :expired | :revoked | :already_accepted |
  :invalid_token}`. Never consumes the token — `accept/3` does that atomically.
  """
  @spec preview(mods(), String.t()) ::
          {:ok, %{invitation: term(), needs_registration?: boolean(), case: :new | :confirmed | :unconfirmed}}
          | {:error, :expired | :revoked | :already_accepted | :invalid_token | :suspended_member}
  def preview(%{} = mods, raw_token) when is_binary(raw_token) do
    RowSecurity.across("the token says for which organization the invitation is", fn ->
      digest = TokenMint.digest(raw_token)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      case find_by_digest(mods.invitation, digest) do
        [%{status: "pending", expires_at: expires_at} = invitation] ->
          if expires_at && DateTime.compare(expires_at, now) == :gt do
            credentials = find_credential(mods, invitation.email_bidx)

            # a suspended member sees it when the link is opened (nothing changes; the accept refuses the same way)
            if suspended_credential?(mods, credentials, invitation.org_id),
              do: {:error, :suspended_member},
              else: preview_case(invitation, credentials)
          else
            {:error, :expired}
          end

        [%{status: "revoked"}] ->
          {:error, :revoked}

        [%{status: "accepted"}] ->
          {:error, :already_accepted}

        [%{status: "expired"}] ->
          {:error, :expired}

        _ ->
          {:error, :invalid_token}
      end
    end)
  end

  defp preview_case(invitation, credentials) do
    kind = credential_case(credentials)
    {:ok, %{invitation: invitation, needs_registration?: kind != :confirmed, case: kind}}
  end

  defp suspended_credential?(mods, [%{id: credential_id}], org_id), do: user_state(mods, credential_id, org_id) == :suspended
  defp suspended_credential?(_mods, _none, _org_id), do: false

  defp credential_case([]), do: :new
  defp credential_case([%{verified_at: nil}]), do: :unconfirmed
  defp credential_case([_confirmed]), do: :confirmed

  # ---------------------------------------------------------------------------
  # Accept — the atomic single-use transition + landing the Role/Membership.
  # ---------------------------------------------------------------------------

  @doc """
  Accept a raw invite token. `opts[:password]` is REQUIRED when `preview/2` reported `needs_registration?: true` (`:new`:
  the password of the account made; `:unconfirmed`: the NEW password the reset path sets, see the moduledoc). Returns
  `{:ok, %{status: :joined, org_id:, credential:, user:, membership:}}` or `{:error, reason}` — `:password_required`,
  `:weak_password`, `:identity_mods_missing`, `:suspended_member`, `:address_taken` (a password was given for an address that has an account by now: nothing is written, the link still works), or one of `preview/2`'s terminal errors (a race
  between `preview/2` and this call still resolves correctly: the atomic transition below is the REAL single-use
  guarantee, not the preview read).
  """
  @spec accept(mods(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def accept(%{} = mods, raw_token, opts \\ []) when is_binary(raw_token) do
    RowSecurity.across("the token says for which organization the invitation is", fn ->
      password = Keyword.get(opts, :password)

      case preview(mods, raw_token) do
        {:ok, %{case: :confirmed}} ->
          do_accept(mods, raw_token, nil)

        {:ok, %{case: kind}} when is_nil(password) and kind in [:new, :unconfirmed] ->
          {:error, :password_required}

        {:ok, %{case: :new}} ->
          with :ok <- PasswordPolicy.validate(password), do: do_accept(mods, raw_token, password)

        {:ok, %{case: :unconfirmed}} ->
          with :ok <- Confirm.require_proof_mods(mods),
               :ok <- PasswordPolicy.validate(password) do
            do_accept(mods, raw_token, password)
          end

        {:error, _reason} ->
          # `preview/2`'s classification is a non-mutating pre-check. For an
          # expired token specifically, the REAL transition (`do_accept`) is
          # what performs the lazy `pending -> expired` PERSIST (`attempt_expire`)
          # — calling it here (rather than returning `preview`'s error verbatim)
          # is what makes `expired` a REACHED row state, not merely inferred.
          # `do_accept` independently re-derives the SAME terminal classification
          # for revoked/accepted/invalid — redundant but harmless.
          do_accept(mods, raw_token, nil)
      end
    end)
  end

  # One transaction: the row locked and marked accepted, the credential's claim lock, the account made or proved, the
  # membership written. A refusal anywhere rolls all of it back, so the invitation stays pending. What follows the commit
  # (the audit rows and the notices) is returned by the transaction as a function and runs after it.
  defp do_accept(mods, raw_token, password) do
    digest = TokenMint.digest(raw_token)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    result =
      mods.repo.transaction(fn ->
        case locked_pending(mods.invitation, digest, now) do
          [invitation | _] ->
            with {:ok, accepted} <- mark_accepted(invitation, now),
                 {:ok, joined, after_commit} <- land_membership(mods, accepted, password) do
              {joined, after_commit}
            else
              {:error, reason} -> mods.repo.rollback(reason)
            end

          [] ->
            mods.repo.rollback(:no_match)
        end
      end)

    case result do
      {:ok, {joined, after_commit}} ->
        after_commit.()
        {:ok, joined}

      {:error, :no_match} ->
        handle_no_match(mods, digest, now)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp mark_accepted(invitation, now) do
    invitation
    |> Ash.Changeset.for_update(:accept, %{accepted_at: now}, authorize?: false)
    # `Ash.update/2` returns a struct scoped to the CHANGESET's own select — explicitly re-select the fields
    # `land_membership/3` reads on the result (`org_id`/`role`/`email_bidx` are otherwise `#Ash.NotLoaded{}`).
    |> Ash.Changeset.select([:id, :org_id, :role, :status, :email_bidx, :expires_at, :accepted_at, :revoked_at])
    |> Ash.update()
  end

  defp handle_no_match(mods, digest, now) do
    case attempt_expire(mods, digest, now) do
      {:ok, _expired} -> {:error, :expired}
      :no_match -> classify_terminal(mods.invitation, digest)
    end
  end

  defp classify_terminal(invitation_mod, digest) do
    case find_by_digest(invitation_mod, digest) do
      [%{status: "revoked"}] -> {:error, :revoked}
      [%{status: "accepted"}] -> {:error, :already_accepted}
      [%{status: "expired"}] -> {:error, :expired}
      _ -> {:error, :invalid_token}
    end
  end

  # The single-use guard is built from Postgres row-locking (`SELECT ... FOR UPDATE`) inside the accept transaction
  # (the `Samen.AuditChain.tip_locked/2` precedent; `Identity.Invitation` carries a vaulted `email`, so its updates are
  # `require_atomic? false`): a concurrent second caller's own `SELECT ... FOR UPDATE` on the SAME row BLOCKS until
  # this transaction commits, then re-evaluates the `status == "pending"` filter against the now-updated row and matches
  # ZERO rows — the single-use property holds under concurrency, not just sequential replay.
  defp attempt_expire(mods, digest, now) do
    mods.repo.transaction(fn ->
      case locked_pending_expired(mods.invitation, digest, now) do
        [invitation | _] ->
          invitation
          |> Ash.Changeset.for_update(:expire, %{}, authorize?: false)
          |> Ash.Changeset.select([:id, :org_id, :role, :status, :email_bidx, :expires_at, :accepted_at, :revoked_at])
          |> Ash.update()
          |> case do
            {:ok, updated} -> updated
            {:error, reason} -> mods.repo.rollback(reason)
          end

        [] ->
          mods.repo.rollback(:no_match)
      end
    end)
    |> case do
      {:ok, updated} -> {:ok, updated}
      {:error, _reason} -> :no_match
    end
  end

  defp locked_pending(invitation_mod, digest, now) do
    invitation_mod
    |> Ash.Query.filter(token_digest == ^digest and status == "pending" and expires_at > ^now)
    |> Ash.Query.lock(:for_update)
    |> Ash.Query.ensure_selected([:id, :org_id, :role, :status, :email_bidx])
    |> Ash.Query.limit(1)
    # authz-scope: pre-auth invite-accept lookup keyed on the unique token digest
    # (<=1 row, FOR UPDATE); the org comes FROM the invitation row
    |> Ash.read!(authorize?: false)
  end

  defp locked_pending_expired(invitation_mod, digest, now) do
    invitation_mod
    |> Ash.Query.filter(token_digest == ^digest and status == "pending" and expires_at <= ^now)
    |> Ash.Query.lock(:for_update)
    |> Ash.Query.ensure_selected([:id, :org_id, :role, :status, :email_bidx])
    |> Ash.Query.limit(1)
    # authz-scope: pre-auth invite-accept lookup keyed on the unique token digest
    # (<=1 row, FOR UPDATE); the org comes FROM the invitation row
    |> Ash.read!(authorize?: false)
  end

  defp find_by_digest(invitation_mod, digest) do
    invitation_mod
    |> Ash.Query.filter(token_digest == ^digest)
    |> Ash.Query.ensure_selected([:id, :org_id, :role, :status, :expires_at, :email_bidx])
    |> Ash.Query.limit(1)
    # authz-scope: pre-auth invite-accept lookup keyed on the unique token digest (<=1 row);
    # the org comes FROM the invitation row, never from the request
    |> Ash.read!(authorize?: false)
  end

  # ---------------------------------------------------------------------------
  # Landing the Role/Membership (and, when needed, a fresh Credential or the proof of an unconfirmed one).
  # ---------------------------------------------------------------------------

  # Inside the accept transaction. `{:ok, joined, after_commit}`.
  defp land_membership(mods, invitation, password) do
    # Two tokens for one address that has no account yet would each make one: the address is serialized for this
    # transaction first, so the second finds the account the first made.
    lock_address(mods, invitation.email_bidx)

    case find_credential(mods, invitation.email_bidx) do
      [] ->
        with {:ok, credential} <- create_credential_for_invite(mods, invitation, password),
             {:ok, user, membership} <- join(mods, invitation, credential) do
          {:ok, joined(invitation, credential, user, membership), after_accept(mods, invitation, credential, user, nil)}
        end

      [found] ->
        # the claim lock first: what the row says under it decides the case
        with {:ok, locked} <- Confirm.lock_claim(mods, found.id) do
          join_existing(mods, invitation, locked, password)
        end
    end
  end

  # The case the preview read and the case under the lock disagree (an account that was confirmed a moment ago is not):
  # no password was asked for, so nothing is written.
  defp join_existing(_mods, _invitation, %{verified_at: nil}, nil), do: {:error, :password_required}

  defp join_existing(mods, invitation, %{verified_at: nil} = credential, password) do
    # An address nobody proved: the person who holds the token proves it through the reset path's own change.
    with :ok <- Confirm.require_proof_mods(mods),
         :ok <- not_suspended(mods, invitation, credential),
         {:ok, done} <- Reset.change_password_in_transaction(mods, credential.id, password),
         {:ok, user, membership} <- join(mods, invitation, credential) do
      finish = fn -> Reset.finish_change_password(mods, credential.id, done, detail: "by=invitation") end
      {:ok, joined(invitation, credential, user, membership), after_accept(mods, invitation, credential, user, finish)}
    end
  end

  # A password was set for an address that had no account when the page was shown, and one exists now (made by another
  # token for the same address): the password is not applied; the person opens the link again and joins.
  defp join_existing(_mods, _invitation, _credential, password) when is_binary(password), do: {:error, :address_taken}

  defp join_existing(mods, invitation, credential, _password) do
    with {:ok, user, membership} <- join(mods, invitation, credential) do
      {:ok, joined(invitation, credential, user, membership), after_accept(mods, invitation, credential, user, nil)}
    end
  end

  defp after_accept(mods, invitation, credential, user, finish) do
    fn ->
      if finish, do: finish.()
      audit_accept(mods, invitation, credential)
      notify_accept(mods, invitation, user)
    end
  end

  defp lock_address(mods, bidx) do
    {:ok, _} = mods.repo.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [bidx])

    # TEST-ONLY seam (like `Confirm.lock_claim/2`'s): `mods[:after_address_lock]`, a zero-arity function, runs while held.
    case Map.get(mods, :after_address_lock) do
      fun when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  defp find_credential(mods, bidx) do
    mods.credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :verified_at])
    |> Ash.Query.limit(1)
    # authz-scope: pre-auth boot-path credential lookup keyed on the unique email blind index (<=1 row)
    |> Ash.read!(authorize?: false)
  end

  defp create_credential_for_invite(_mods, _invitation, nil), do: {:error, :password_required}

  defp create_credential_for_invite(mods, invitation, password) do
    {hash, scheme} = Hasher.hash(password)

    mods.credential
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:email_bidx, invitation.email_bidx)
    |> Ash.Changeset.force_change_attribute(:password_hash, hash)
    |> Ash.Changeset.force_change_attribute(:hash_scheme, scheme)
    # Token possession IS the email-ownership proof (ADR-035 §5 A5) — the
    # invite-minted credential is pre-verified, no separate email_verify loop.
    |> Ash.Changeset.force_change_attribute(:verified_at, DateTime.utc_now() |> DateTime.truncate(:second))
    |> Ash.create()
  end

  # `{:error, :suspended_member}` for a person whose membership in the organisation is neither active nor removed; nothing
  # reactivates it.
  defp not_suspended(mods, invitation, credential) do
    if user_state(mods, credential.id, invitation.org_id) == :suspended, do: {:error, :suspended_member}, else: :ok
  end

  defp join(mods, invitation, credential) do
    with :ok <- not_suspended(mods, invitation, credential) do
      case find_user(mods, credential.id, invitation.org_id) do
        [user] ->
          with {:ok, membership} <- ensure_membership(mods, user, invitation), do: {:ok, user, membership}

        [] ->
          with {:ok, user} <- create_user_for_invite(mods, invitation, credential),
               {:ok, membership} <- create_membership(mods, invitation.org_id, user.id, invitation.role) do
            {:ok, user, membership}
          end
      end
    end
  end

  # ADR-035 §5 A10 (T09) — `auth.invite_accepted`'s notify half. The ADR names
  # TWO recipients ("inviter (accepted); org admins (accepted)"); ONLY "org
  # admins" is resolvable here — `Identity.Invitation` stores no "invited_by"
  # reference (would need a new column + a 3-host mirror migration, out of
  # this task's scope), so the literal "inviter" recipient is not addressable.
  # "Org admins" (role >= :admin, the SAME rank `RoleAtLeast(:admin)` gates
  # `create/3` with) ARE resolvable via the existing `mods.membership` — every
  # admin/owner in the invitation's org gets the security notice. Best-effort
  # (`Notify.security_notice/4` never raises); the invitee's email never
  # appears in the body (token-blind — INV-1).
  defp notify_accept(mods, invitation, user) do
    mods.membership
    # a suspended or removed person is no admin of the organisation now
    |> Ash.Query.filter(org_id == ^invitation.org_id and role in [:owner, :admin] and status == "active")
    |> Ash.Query.ensure_selected([:id, :user_id])
    |> Ash.read!(authorize?: false)
    |> Enum.each(fn membership ->
      Notify.security_notice(
        invitation.org_id,
        membership.user_id,
        "invite_accepted",
        fn -> gettext("A new team member accepted their invitation and joined your org.") end,
        %{"user_id" => user.id}
      )
    end)
  rescue
    e ->
      Samen.Observability.Failure.report_write(:invite_notify_accept, nil, e)
      :ok
  end

  defp joined(invitation, credential, user, membership) do
    %{status: :joined, org_id: invitation.org_id, credential: credential, user: user, membership: membership}
  end

  defp find_user(mods, credential_id, org_id) do
    mods.user
    |> Ash.Query.filter(credential_id == ^credential_id and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:id, :org_id, :credential_id])
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
  end

  defp find_membership(mods, user_id, org_id) do
    mods.membership
    |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:id, :role, :org_id, :user_id, :status])
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
  end

  defp ensure_membership(mods, user, invitation) do
    case find_membership(mods, user.id, invitation.org_id) do
      [%{status: status} = membership] ->
        if Members.standing(status) == :removed,
          do: Members.reactivate(membership, invitation.role),
          else: {:ok, membership}

      [] ->
        create_membership(mods, invitation.org_id, user.id, invitation.role)
    end
  end

  # The invitee's OWN email, resolved through the SAME tenant-plane
  # PiiResolution seam every own-org read uses (the "tenant-as-owner rule" —
  # no operator reveal grant needed, this is a plain plane-scoped read of the
  # invitation's own org). Best-effort: a resolver hiccup leaves the new
  # User's emails empty rather than blocking the join (the credential/
  # membership landing is what MUST succeed).
  #
  # A revealed composite vault value arrives as its JSON-serialized plaintext
  # (the ProfileLive `decode_composite/1` posture) — `decode_email/1` handles
  # every shape `create/3`'s `email: [email_string]` write can round-trip as.
  defp reveal_invitation_email(mods, invitation) do
    actor = %{
      id: "invite:#{invitation.id}",
      org_id: invitation.org_id,
      role: :member,
      kind: :tenant,
      plane: :tenant
    }

    # the row is read with its address: the struct a transition returns is selected without it
    rows =
      mods.invitation
      |> Ash.Query.filter(id == ^invitation.id)
      |> Ash.Query.select([:id, :org_id, :email])
      |> Ash.Query.limit(1)
      # authz-scope: the invitation this call is already acting on, keyed on its id (<=1 row); the address is resolved
      # below on the tenant plane of its own organisation
      |> Ash.read!(authorize?: false)

    case Samen.Api.PiiResolution.resolve(rows, mods.invitation, actor, repo: mods.repo) do
      [%{email: value}] -> decode_email(value)
      _ -> :error
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:invite_reveal_invitation_email, nil, e)
      :error
  end

  defp decode_email(<<c, _::binary>> = json) when c in [?{, ?[] do
    case Jason.decode(json) do
      {:ok, [address | _]} when is_binary(address) -> {:ok, address}
      {:ok, [%{"address" => address} | _]} when is_binary(address) -> {:ok, address}
      {:ok, %{"entries" => [%{"address" => address} | _]}} when is_binary(address) -> {:ok, address}
      _ -> :error
    end
  end

  defp decode_email(%Samen.Type.Emails{entries: [%{address: address} | _]}) when is_binary(address),
    do: {:ok, address}

  defp decode_email(_), do: :error

  defp create_user_for_invite(mods, invitation, credential) do
    emails =
      case reveal_invitation_email(mods, invitation) do
        {:ok, address} -> [%{label: "primary", address: address}]
        :error -> []
      end

    mods.user
    |> Ash.Changeset.for_create(:create, %{org_id: invitation.org_id, emails: emails}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential.id)
    |> Ash.create()
  end

  defp create_membership(mods, org_id, user_id, role) do
    mods.membership
    |> Ash.Changeset.for_create(:create, %{org_id: org_id, user_id: user_id, role: role}, authorize?: false)
    # `Ash.create!/2` does not load `:org_id` by default on the returned
    # struct (a CoreAttributes-injected column) — callers (`joined/4`'s
    # `membership.org_id` assertion) need it loaded.
    |> Ash.Changeset.select([:id, :org_id, :role, :status, :user_id])
    |> Ash.create()
  end

  defp audit_accept(mods, invitation, credential) do
    Audit.auth_event(mods.repo,
      event: "invite_accepted",
      subject_id: invitation.id,
      actor_id: credential.id
    )
  end

  # ---------------------------------------------------------------------------
  # Revoke — admin-gated pending -> revoked cancel.
  # ---------------------------------------------------------------------------

  @doc """
  Revoke a PENDING invitation. `scope` is the REVOKER's actor scope (admin+,
  org-scoped — `Invitation.:revoke`'s policy). `{:ok, invitation}`,
  `{:error, :not_found}` (unknown id, cross-org id, or not `pending` — one
  outcome, no existence oracle), or a policy `{:error, reason}`.
  """
  @spec revoke(mods(), Samen.Scope.t() | map(), String.t()) :: {:ok, term()} | {:error, term()}
  def revoke(%{} = mods, scope, invitation_id) when is_binary(invitation_id) do
    RowSecurity.with_org(scope_org_id(scope), fn ->
      with [invitation | _] <- find_pending_for_scope(mods, scope, invitation_id) do
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        invitation
        |> Ash.Changeset.for_update(:revoke, %{revoked_at: now}, scope: scope)
        |> Ash.update(scope: scope)
        |> case do
          {:ok, updated} ->
            Audit.auth_event(mods.repo,
              event: "invite_revoked",
              subject_id: updated.id,
              actor_id: actor_id(scope)
            )

            {:ok, updated}

          {:error, reason} ->
            # A row that stopped being pending between the read and the write (an accept won the race) matches zero
            # rows: the same one outcome as any other not-pending invite.
            if stale?(reason), do: {:error, :not_found}, else: {:error, reason}
        end
      else
        _ -> {:error, :not_found}
      end
    end)
  rescue
    e -> {:error, e}
  end

  defp stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))
  defp stale?(_), do: false

  defp find_pending_for_scope(mods, scope, invitation_id) do
    mods.invitation
    |> Ash.Query.filter(id == ^invitation_id and status == "pending")
    |> Ash.Query.limit(1)
    |> Ash.read!(scope: scope)
  end

  # ---------------------------------------------------------------------------
  # Scope helpers.
  # ---------------------------------------------------------------------------

  defp actor_id(%Samen.Scope{actor: %{id: id}}), do: id
  defp actor_id(%{id: id}), do: id
  defp actor_id(_), do: nil

  defp scope_org_id(%Samen.Scope{actor: %{org_id: org_id}}), do: org_id
  defp scope_org_id(%{org_id: org_id}), do: org_id
  defp scope_org_id(_), do: nil
end
