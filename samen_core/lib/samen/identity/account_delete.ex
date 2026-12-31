defmodule Samen.Identity.AccountDelete do
  @moduledoc """
  A signed-in person deletes their own account.

  `plan/2` says what it concerns: every organization the person belongs to, and what happens there.

    * `:leaves`: other people are members, and one of them is an owner. The person leaves.
    * `:alone`: nobody else is a member. The person leaves, and the organization stays without members: its data is the operator's to close.
    * `:last_owner`: other people are members, none of them is an active owner, and the person is. The deletion is refused.
    * What `mods[:held_by]` answers instead of `:alone`: the app's reason why this organization must not lose its only member, `:operator` for the one that
      runs the app and `:subscribed` for one that still pays and whose member can end that. The deletion is refused.

  `run/3` does it, all or nothing, in one transaction: under the lock of every one of those organizations and the credential's claim lock the
  person proves again that it is them (`Samen.Identity.Reauth`), the plan is made again from the locked rows, each membership is removed as the
  members page removes one (`Samen.Identity.Members`: the API keys and the open invitations go too), and the erasure of each user row is asked
  for (`Samen.Erasure.Requests`), with the person as the one who asks. Then the sign-in goes: the linked providers, two-factor, the password, the
  mailed links and codes, the sessions, and the index of the address, so the address is free for a new account.

  The erasure itself runs in the background like every other. Its state is on the privacy page of the organization.
  """

  require Ash.Query

  alias Samen.Auth.{BlindIndexErasure, SessionRevoke}
  alias Samen.Identity.{Members, OidcLink, Reauth, Totp}
  alias Samen.RowSecurity
  alias Samen.Scopes.Identity.Audit

  @type standing :: :leaves | :alone | :last_owner | :operator | :subscribed
  # a standing that refuses the deletion => the error
  @refused %{last_owner: :last_owner, operator: :operator_only, subscribed: :subscribed}
  @type place :: %{org_id: String.t(), user_id: String.t(), name: String.t() | nil, standing: standing()}

  @doc "What the deletion of the account `credential_id` does in each organization, sorted by its id."
  @spec plan(map(), String.t()) :: [place()]
  def plan(mods, credential_id) when is_binary(credential_id) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      for %{id: user_id, org_id: org_id} <- users(mods, credential_id),
          standing = Members.leaving(mods, org_id, user_id),
          standing != :no_member do
        standing = if standing == :alone, do: held_by(mods, org_id, user_id) || :alone, else: standing
        %{org_id: org_id, user_id: user_id, name: name(mods, org_id), standing: standing}
      end
    end)
  end

  defp held_by(%{held_by: held_by}, org_id, user_id) when is_function(held_by, 2), do: held_by.(org_id, user_id)
  defp held_by(_mods, _org_id, _user_id), do: nil

  @doc false
  # Whether an organization of this `standing` refuses the deletion.
  @spec refused?(standing()) :: boolean()
  def refused?(standing), do: is_map_key(@refused, standing)

  @doc """
  Delete the account. `answer` is what `Samen.Identity.Reauth.run/4` asks for. `{:ok, proof, places}`, or `{:error, reason}` with nothing
  changed: what `Reauth` answers, `:last_owner`, `:operator_only`, `:subscribed`, or `:changed` when the person joined an organization meanwhile.
  """
  @spec run(map(), String.t(), String.t()) :: {:ok, Reauth.proof(), [place()]} | {:error, term()}
  def run(mods, credential_id, answer) when is_binary(credential_id) and is_binary(answer) do
    RowSecurity.across("an account can be in more than one organization", fn ->
      mods.repo.transaction(fn ->
        seen = mods |> users(credential_id) |> Enum.map(& &1.org_id)
        # the organizations first, in one order: the order of every other write that removes a member
        Enum.each(seen, &Members.lock_org(mods, &1))

        case Reauth.run(mods, credential_id, answer, &delete(mods, &1, seen)) do
          {:ok, proof, done} -> {proof, done}
          {:error, reason} -> mods.repo.rollback(reason)
        end
      end)
      |> case do
        {:ok, {proof, %{digests: digests, places: places}}} ->
          SessionRevoke.notify_revoked(mods, digests)
          {:ok, proof, places}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp delete(mods, credential, seen) do
    places = plan(mods, credential.id)

    cond do
      Enum.any?(places, &(&1.org_id not in seen)) -> {:error, :changed}
      place = Enum.find(places, &refused?(&1.standing)) -> {:error, @refused[place.standing]}
      true -> write(mods, credential, places)
    end
  end

  defp write(mods, %{id: id} = credential, places) do
    with :ok <- each(places, &leave(mods, &1)),
         :ok <- each(users(mods, id), &erase(mods, &1)),
         {:ok, _} <- OidcLink.remove_identities(mods, id),
         {:ok, _} <- Totp.disable(Map.take(mods, [:credential, :repo]), id),
         digests = SessionRevoke.live_token_digests(mods.session, id),
         :ok <- destroy(mods.session, id),
         :ok <- destroy(mods.auth_token, id),
         {:ok, _} <- close(credential),
         {:ok, _} <- Audit.auth_event(mods.repo, event: "auth.account_deleted", subject_id: id, actor_id: id, detail: "organizations=#{length(places)}") do
      {:ok, %{digests: digests, places: places}}
    end
  end

  defp leave(mods, place), do: Members.leave(mods, place.org_id, place.user_id)

  # The profile in every organization, those the person was removed from included.
  defp erase(mods, %{id: user_id, org_id: org_id}) do
    case Samen.Erasure.Requests.request(user_id, org_id, user_id, repo: mods.repo) do
      :ok -> :ok
      {:error, done} when done in [:already_requested, :already_erased] -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # What is left of the credential signs nobody in and matches no address.
  defp close(credential) do
    credential
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attributes(%{password_hash: nil, hash_scheme: nil, verified_at: nil, email_bidx: BlindIndexErasure.fresh_sentinel()})
    |> Ash.update()
  end

  defp destroy(resource, credential_id) do
    resource
    |> Ash.Query.filter(credential_id == ^credential_id)
    |> Ash.bulk_destroy(:destroy, %{}, authorize?: false, return_errors?: true, strategy: :stream)
    |> case do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end

  defp users(mods, credential_id) do
    mods.user
    |> Ash.Query.filter(credential_id == ^credential_id)
    |> Ash.Query.sort(org_id: :asc, id: :asc)
    |> Ash.Query.select([:id, :org_id])
    # authz-scope: the user rows of the one credential whose person acts
    |> Ash.read!(authorize?: false)
  end

  defp name(mods, org_id) do
    mods.org
    |> Ash.Query.filter(id == ^org_id)
    |> Ash.Query.select([:id, :name])
    # authz-scope: the name of an organization the person who acts is a member of
    |> Ash.read_one!(authorize?: false)
    |> then(&(&1 && &1.name))
  end

  defp each(rows, fun) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fun.(row) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
