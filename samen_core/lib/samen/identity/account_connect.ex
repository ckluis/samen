defmodule Samen.Identity.AccountConnect do
  @moduledoc """
  Connects a sign-in to a user an organisation already has: the person keeps their user row, and with it their role, their API keys
  and everything they made, and signs in to it from then on. The users of an app that had no sign-in get one this way.

  `find/4` says which user would be connected and writes nothing. `connect/4` does it. Both take the address the person will sign in
  with and the organisation, and answer `{:ok, found}` only when all of this holds:

    * exactly one user of the organisation has that address in the profile, or `opts[:user_id]` names one user of the organisation. An
      address is compared by its blind index (`Samen.Auth.BlindIndex`), as at sign-in, and never returned;
    * that user has no sign-in, an active membership, and was not erased;
    * no other user of the organisation has the account of that address, and that account, if there is one, is confirmed.

  When the vault cannot open the address of a user who was not erased, the answer is `{:error, {:unreadable, count}}`: it could be the
  address of a second user.

  An address with no account gets one, confirmed, with the password given; an account that exists keeps its password and is connected. The
  link, the account and the audit row `identity.auth.account_connected by=server_command` are one transaction. It holds the user's row, and
  the claim lock of an account that exists (`Samen.Identity.Confirm.lock_claim/2`), and judges what it read before the locks again
  under them.

  For server commands only, as `Samen.Identity.AccountCreate`: `Samen.AccountCreateReachTest` scans the sources that may not name it.
  """

  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Auth.{Hasher, PasswordPolicy}
  alias Samen.Identity.{Confirm, MailRecipient, Members, Register}
  alias Samen.RowSecurity
  alias Samen.Scopes.Identity.Audit

  @batch 200

  @typedoc "`account` is `:new`, or the id of the account the address has; `listed?` says whether the user's profile has the address."
  @type found :: %{user_id: String.t(), role: atom(), account: :new | String.t(), listed?: boolean()}

  @type refusal ::
          :no_user
          | {:several_users, pos_integer()}
          | {:unreadable, pos_integer()}
          | :erased
          | :already_connected
          | :has_sign_in
          | :not_a_member
          | :account_of_another_user
          | :unconfirmed
          | term()

  @doc "The user `connect/4` would connect, or why it would not. `{:error, :already_connected}` when the address signs in as that user."
  @spec find(String.t(), String.t(), map(), keyword()) :: {:ok, found()} | {:error, refusal()}
  def find(email, org_id, mods, opts \\ []) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      with {:ok, bidx} <- Samen.Auth.BlindIndex.compute(email),
           {:ok, user_id, listed?} <- the_user(opts[:user_id], org_id, bidx, mods),
           {:ok, found} <- judge(user_id, org_id, bidx, mods) do
        {:ok, Map.put(found, :listed?, listed?)}
      end
    end)
  end

  @doc """
  Connect the sign-in. `password` is read only when the address has no account; `{:error, :weak_password}` when it is too weak then.

  `opts[:before_lock]` is TEST-ONLY: a zero-arity function run in the transaction after the user was found and before the locks.
  """
  @spec connect(String.t(), String.t(), String.t() | nil, map(), keyword()) :: {:ok, found()} | {:error, refusal()}
  def connect(email, org_id, password, mods, opts \\ []) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      with :ok <- Confirm.require_proof_mods(mods),
           {:ok, found} <- find(email, org_id, mods, opts),
           :ok <- if(found.account == :new, do: PasswordPolicy.validate(password), else: :ok),
           {:ok, bidx} <- Samen.Auth.BlindIndex.compute(email) do
        hashed = if found.account == :new, do: Hasher.hash(password)

        case mods.repo.transaction(fn -> write(found, org_id, bidx, hashed, mods, opts) end) do
          {:ok, {credential_id, proof}} ->
            if proof, do: Confirm.finish_proof(mods, credential_id, proof, [])
            {:ok, found}

          {:error, reason} ->
            if Register.address_taken?(reason), do: {:error, :address_taken}, else: {:error, reason}
        end
      end
    end)
  end

  # -- which user ----------------------------------------------------------------------------------------------------------------

  defp the_user(nil, org_id, bidx, mods) do
    case holders(org_id, bidx, mods, nil, {[], 0}) do
      {_, unread} when unread > 0 -> {:error, {:unreadable, unread}}
      {[], 0} -> {:error, :no_user}
      {[id], 0} -> {:ok, id, true}
      {ids, 0} -> {:error, {:several_users, length(ids)}}
    end
  end

  defp the_user(user_id, org_id, bidx, mods) do
    # authz-scope: server command, the one user id the operator names, in the organisation they name (<=1 row)
    case mods.user |> Ash.Query.filter(id == ^user_id and org_id == ^org_id) |> Ash.Query.select([:id, :emails]) |> Ash.read!(authorize?: false) do
      [user] -> {:ok, user.id, holds([user], bidx, mods) == {[user.id], 0}}
      [] -> {:error, :no_user}
    end
  end

  # every user of the organisation, `@batch` rows at a time
  defp holders(org_id, bidx, mods, last, {ids, unread}) do
    query = mods.user |> Ash.Query.filter(org_id == ^org_id) |> Ash.Query.select([:id, :emails]) |> Ash.Query.sort(id: :asc) |> Ash.Query.limit(@batch)

    # authz-scope: server command, the users of the organisation the operator names; only ids and counts leave this module
    rows = if(last, do: Ash.Query.filter(query, id > ^last), else: query) |> Ash.read!(authorize?: false)
    {more, blank} = holds(rows, bidx, mods)
    seen = {ids ++ more, unread + blank}
    if length(rows) < @batch, do: seen, else: holders(org_id, bidx, mods, List.last(rows).id, seen)
  end

  # the ids of the rows with the address, and how many rows could not be read; the address of an erased person is gone
  defp holds(rows, bidx, mods) do
    rows = PiiResolution.resolve(rows, mods.user, %{plane: :tenant}, repo: mods.repo)
    unread = for %{id: id, emails: %Samen.Masked{}} <- rows, not erased?(id, mods), do: id
    {for(row <- rows, Enum.any?(MailRecipient.addresses(row.emails), &(Samen.Auth.BlindIndex.compute(&1) == {:ok, bidx})), do: row.id), length(unread)}
  end

  defp erased?(user_id, mods), do: Samen.Vault.vault_state(user_id, mods.repo) == :erased

  # -- whether it may be connected -------------------------------------------------------------------------------------------------

  defp judge(user_id, org_id, bidx, mods) do
    account = Register.existing_credential_id(mods, bidx)
    held = held(user_id, mods)

    cond do
      erased?(user_id, mods) -> {:error, :erased}
      held != nil and held == account -> {:error, :already_connected}
      held != nil -> {:error, :has_sign_in}
      account != nil and in_organisation?(account, org_id, mods) -> {:error, :account_of_another_user}
      true -> with {:ok, role} <- active_role(user_id, org_id, mods), :ok <- confirmed(account, mods), do: {:ok, %{user_id: user_id, role: role, account: account || :new}}
    end
  end

  defp held(user_id, mods) do
    # authz-scope: server command, the one user found above (<=1 row)
    [%{credential_id: id}] = mods.user |> Ash.Query.filter(id == ^user_id) |> Ash.Query.select([:id, :credential_id]) |> Ash.read!(authorize?: false)
    id
  end

  defp in_organisation?(credential_id, org_id, mods) do
    # authz-scope: server command, whether the account has a user in the organisation the operator names; a boolean leaves
    mods.user |> Ash.Query.filter(credential_id == ^credential_id and org_id == ^org_id) |> Ash.exists?(authorize?: false)
  end

  defp active_role(user_id, org_id, mods) do
    # authz-scope: server command, the memberships of that user in that organisation
    mods.membership
    |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id)
    |> Ash.Query.select([:id, :role, :status])
    |> Ash.read!(authorize?: false)
    |> Enum.find(&(Members.standing(&1.status) == :active))
    |> case do
      nil -> {:error, :not_a_member}
      %{role: role} -> {:ok, role}
    end
  end

  defp confirmed(nil, _mods), do: :ok

  defp confirmed(credential_id, mods) do
    # authz-scope: server command, keyed on the one credential id; a boolean leaves
    if mods.credential |> Ash.Query.filter(id == ^credential_id and not is_nil(verified_at)) |> Ash.exists?(authorize?: false), do: :ok, else: {:error, :unconfirmed}
  end

  # -- the one transaction ---------------------------------------------------------------------------------------------------------

  defp write(found, org_id, bidx, hashed, mods, opts) do
    if hook = opts[:before_lock], do: hook.()

    with :ok <- claim(found.account, mods),
         {:ok, user} <- lock_user(found.user_id, mods),
         {:ok, now} <- judge(found.user_id, org_id, bidx, mods),
         :ok <- if(now == Map.delete(found, :listed?), do: :ok, else: {:error, :changed}),
         {:ok, credential_id, proof} <- account(found.account, bidx, hashed, mods),
         {:ok, _} <- user |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:credential_id, credential_id) |> Ash.update(),
         {:ok, _} <- audit(credential_id, found.user_id, org_id, mods) do
      {credential_id, proof}
    else
      {:error, reason} -> mods.repo.rollback(reason)
    end
  end

  defp claim(:new, _mods), do: :ok
  defp claim(credential_id, mods), do: with({:ok, _} <- Confirm.lock_claim(mods, credential_id), do: :ok)

  defp lock_user(user_id, mods) do
    # authz-scope: server command, the one user found above (<=1 row)
    case mods.user |> Ash.Query.filter(id == ^user_id) |> Ash.Query.select([:id, :org_id, :credential_id]) |> Ash.Query.lock("FOR NO KEY UPDATE") |> Ash.read!(authorize?: false) do
      [user] -> {:ok, user}
      [] -> {:error, :no_user}
    end
  end

  defp account(:new, bidx, {hash, scheme}, mods) do
    with {:ok, credential} <- Register.create_credential(mods, bidx, hash, scheme),
         {:ok, proof} <- Confirm.prove(mods, credential.id),
         do: {:ok, credential.id, proof}
  end

  defp account(credential_id, _bidx, _hashed, _mods), do: {:ok, credential_id, nil}

  defp audit(credential_id, user_id, org_id, mods) do
    Audit.auth_event(mods.repo, event: "auth.account_connected", subject_id: credential_id, actor_id: credential_id, correlation_id: org_id, detail: "by=server_command user=#{user_id}")
  end
end
