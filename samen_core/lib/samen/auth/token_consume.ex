defmodule Samen.Auth.TokenConsume do
  @moduledoc """
  ADR-035 §4.2 — the ONE atomic single-use consume discipline shared by every
  emailed `AuthToken` context (A2 `:email_verify`, A3 `:password_reset`;
  `:email_change`/`:totp_pending` ride the SAME action when their owning
  requirements land). Consumption is exactly one atomic statement: `UPDATE ...
  SET consumed_at = now() WHERE token_digest = $1 AND context = $2 AND
  consumed_at IS NULL AND expires_at > $3 RETURNING` — realized as an
  `Ash.bulk_update!/4` over a query already narrowed to that WHERE shape,
  forced to `strategy: [:atomic]` (a single SQL statement; never a
  read-then-write race window), targeting the resource's `:consume` action
  (`accept []`, `change set_attribute(:consumed_at, arg(:consumed_at))` — see
  `Samen.Scopes.Identity.Blueprint.define_auth_token/6`).

  A replayed (already-consumed) or expired token, or a digest/context that
  matches no row, all resolve to the SAME `:error` — zero rows updated, one
  generic outcome, no oracle distinguishing WHY. Two callers racing the SAME
  digest: only the FIRST to commit sees its row match (`is_nil(consumed_at)`);
  the second's WHERE clause no longer matches once the first's UPDATE commits
  (the row lock serializes them) — the single-use property holds even under
  concurrency, not just sequential replay.
  """

  require Ash.Query

  @doc """
  Atomically consume the `AuthToken` whose `token_digest` is `digest` and
  whose `context` matches `context`. Returns `{:ok, auth_token}` (the
  post-consume row, `credential_id`/`sent_to_bidx` selected) on success,
  `:error` when zero rows matched.
  """
  @spec consume_once(module(), String.t(), atom()) :: {:ok, term()} | :error
  def consume_once(auth_token_mod, digest, context)
      when is_binary(digest) and is_atom(context) do
    now = DateTime.utc_now()

    result =
      auth_token_mod
      |> Ash.Query.filter(
        token_digest == ^digest and context == ^context and is_nil(consumed_at) and
          expires_at > ^now
      )
      |> Ash.Query.ensure_selected([:id, :credential_id, :context, :consumed_at, :sent_to_bidx])
      |> Ash.bulk_update!(:consume, %{consumed_at: now},
        authorize?: false,
        strategy: [:atomic],
        return_records?: true,
        return_errors?: true
      )

    case result do
      %Ash.BulkResult{status: :success, records: [row | _]} -> {:ok, row}
      _ -> :error
    end
  end

  @doc """
  Make every unused, unexpired `context` token of `credential_id` that was minted BEFORE `newest` unusable, in the strict
  order of mint instant (`inserted_at`, microsecond precision) and then `id`: a row is revoked when its `inserted_at` is
  earlier than `newest`'s, or equal and its `id` lower. `newest` itself, and every row later than it in that order,
  stays. `newest` is the token row just minted and sent. The same atomic `:consume` statement as `consume_once/3`, so
  a revoked token answers exactly like a consumed one. A mint ends the pairs minted before it; of requests made at the
  same instant exactly one pair works (the highest in the order). Returns `{:ok, count}` or `{:error, reason}`.
  """
  @spec revoke_unused(module(), String.t(), atom(), map()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def revoke_unused(auth_token_mod, credential_id, context, %{id: newest_id})
      when is_binary(credential_id) and is_atom(context) do
    case minted_at(auth_token_mod, newest_id) do
      {:ok, minted_at} -> revoke_before(auth_token_mod, credential_id, context, minted_at, newest_id)
      {:error, _} = error -> error
    end
  end

  @doc """
  The unused, unexpired `context` tokens (`:id`, `:credential_id`, `:token_digest` selected) that `where` names,
  WITHOUT consuming any: `{:digest, digest}` the one token with that digest, or `{:credential, credential_id}` that
  credential's own tokens. A read for a caller that must check something before it consumes (a second factor, a
  code), so a wrong guess burns nothing.
  """
  @spec live_rows(module(), atom(), {:digest, String.t()} | {:credential, String.t()}) :: [map()]
  def live_rows(auth_token_mod, context, where) when is_atom(context) do
    now = DateTime.utc_now()

    query =
      case where do
        {:digest, digest} ->
          Ash.Query.filter(auth_token_mod, token_digest == ^digest and context == ^context and is_nil(consumed_at) and expires_at > ^now)

        {:credential, credential_id} ->
          Ash.Query.filter(auth_token_mod, credential_id == ^credential_id and context == ^context and is_nil(consumed_at) and expires_at > ^now)
      end

    query
    |> Ash.Query.select([:id, :credential_id, :token_digest])
    # authz-scope: pre-auth peek at the live tokens of ONE token digest or ONE credential (the second factor or the
    # code is not verified yet, so no actor exists); nothing is consumed
    |> Ash.read!(authorize?: false)
  end

  @doc """
  Make every unused, unexpired token of `credential_id` in any of `contexts` unusable, whenever it was minted. The
  same atomic `:consume` statement as `consume_once/3`. Used when a credential is confirmed: the link and the code
  that were not used die with it. Returns `{:ok, count}` or `{:error, reason}`.
  """
  @spec revoke_all_unused(module(), String.t(), [atom()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def revoke_all_unused(auth_token_mod, credential_id, contexts)
      when is_binary(credential_id) and is_list(contexts) do
    now = DateTime.utc_now()

    auth_token_mod
    |> Ash.Query.filter(
      credential_id == ^credential_id and context in ^contexts and is_nil(consumed_at) and expires_at > ^now
    )
    |> bulk_revoke(now)
  end

  # The mint time is read from the row (the record a create returns need not carry it).
  defp minted_at(auth_token_mod, id) do
    auth_token_mod
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.ensure_selected([:id, :inserted_at])
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{inserted_at: %DateTime{} = at}} -> {:ok, at}
      {:ok, _} -> {:error, :token_not_found}
      {:error, _} = error -> error
    end
  end

  defp revoke_before(auth_token_mod, credential_id, context, minted_at, newest_id) do
    now = DateTime.utc_now()

    auth_token_mod
    |> Ash.Query.filter(
      credential_id == ^credential_id and context == ^context and
        (inserted_at < ^minted_at or (inserted_at == ^minted_at and id < ^newest_id)) and is_nil(consumed_at) and expires_at > ^now
    )
    |> bulk_revoke(now)
  end

  # The one atomic `:consume` statement over an already-narrowed query, for every revoke.
  defp bulk_revoke(query, now) do
    result =
      Ash.bulk_update(query, :consume, %{consumed_at: now},
        authorize?: false,
        strategy: [:atomic],
        return_records?: true,
        return_errors?: true
      )

    case result do
      %Ash.BulkResult{status: :success, records: records} when is_list(records) -> {:ok, length(records)}
      %Ash.BulkResult{status: :success} -> {:ok, 0}
      %Ash.BulkResult{errors: errors} -> {:error, List.first(List.wrap(errors)) || :unknown}
    end
  end
end
