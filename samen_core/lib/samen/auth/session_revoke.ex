defmodule Samen.Auth.SessionRevoke do
  @moduledoc """
  ADR-035 §4.3 — the revoke half of the session discipline, three shapes:

    * `revoke_all/2` — EVERY live session for a credential. Password reset
      (A3) and any 2FA change (A7) both trigger this ("Password reset (A3)
      and any 2FA change (A7) revoke all other sessions" — spec-questions
      c3); A3's reset revokes even the session that requested it (the c3
      ruling: the user re-authenticates — no "except current" carve-out at
      reset time).
    * `revoke_one/3` (A4/T04) — a single, individually-chosen session
      (Settings/Security's per-row "revoke" control). Scoped by
      `credential_id` ownership as a defense-in-depth check: a caller cannot
      revoke a session belonging to a DIFFERENT credential by guessing/
      supplying an id, even if the web layer's own authz already scoped the
      request to "my sessions."
    * `revoke_others/3` (A4/T04) — every live session EXCEPT one (the
      "revoke all other sessions" Settings/Security control, and the c3
      concurrent-session policy's ordinary revoke-all-others shape, distinct
      from A3's revoke-ALL-including-current).

  Revocation is row-level and immediate: the next `Samen.Auth.SessionResolve.resolve/2`
  against a revoked row fails — no stateless-JWT non-revocability window.
  """

  require Ash.Query

  @doc """
  The token digests of the credential's LIVE (`revoked_at IS NULL`) sessions — read BEFORE a
  revoke so the web layer can disconnect exactly the LiveView sockets those sessions hold
  open (`Samen.Web.Auth.SessionSockets`; a revocation is only "immediate" for new requests
  unless the connected sockets are told). The digest is the one thing a session cookie and
  its row share without the raw token ever being stored.

  Options: `:only` (a single session id) or `:except` (every session but this id).
  """
  @spec live_token_digests(module(), String.t(), keyword()) :: [String.t()]
  def live_token_digests(session_mod, credential_id, opts \\ []) when is_binary(credential_id) do
    query =
      session_mod
      |> Ash.Query.filter(credential_id == ^credential_id and is_nil(revoked_at))
      |> Ash.Query.select([:id, :token_digest])

    query =
      case {Keyword.get(opts, :only), Keyword.get(opts, :except)} do
        {id, _} when is_binary(id) -> Ash.Query.filter(query, id == ^id)
        {_, id} when is_binary(id) -> Ash.Query.filter(query, id != ^id)
        _ -> query
      end

    # authz-scope: per-credential session read keyed on the caller's own authenticated
    # credential id; sessions are org-less identity-spine rows (same as `SessionList.list_live/2`)
    query |> Ash.read!(authorize?: false) |> Enum.map(& &1.token_digest)
  end

  @doc """
  Tell the host's optional `mods[:on_sessions_revoked]` hook (a 1-arity fun over the revoked sessions' token digests)
  which sessions were revoked, so the web layer can disconnect the LiveView sockets they hold open. Best-effort: a
  failing hook is reported and never fails the revoke it follows.
  """
  @spec notify_revoked(map(), [String.t()]) :: :ok
  def notify_revoked(mods, digests) do
    case Map.get(mods, :on_sessions_revoked) do
      fun when is_function(fun, 1) ->
        try do
          fun.(digests)
        rescue
          e -> Samen.Observability.Failure.report_write(:session_revoke_notify, nil, e)
        end

        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Revoke every live (`revoked_at IS NULL`) `Identity.Session` row belonging
  to `credential_id`. Idempotent — a credential with zero live sessions is a
  no-op, not an error.
  """
  @spec revoke_all(module(), String.t()) :: :ok
  def revoke_all(session_mod, credential_id) when is_binary(credential_id) do
    now = DateTime.utc_now()

    session_mod
    |> Ash.Query.filter(credential_id == ^credential_id and is_nil(revoked_at))
    |> Ash.bulk_update!(:revoke, %{revoked_at: now}, authorize?: false, return_errors?: true)

    :ok
  end

  @doc """
  Revoke exactly ONE session (`session_id`), scoped to `credential_id` — a
  session belonging to a different credential is refused (`{:error,
  :not_found}`), never silently a no-op success. `{:ok, :revoked}` on
  success (idempotent: revoking an already-revoked session of yours is still
  a success, not an error). `{:error, :revoke_failed}` when the session is
  yours and still LIVE after the attempt — a failed revoke is never reported
  as a success.

  The answer is read back from the ROW, never from the bulk update's result.
  `Ash.bulk_update/4` returns a bare `%Ash.BulkResult{}` (this used to match
  `{:ok, %Ash.BulkResult{}}`, which never matched, so every call fell to a
  fallback that answered `{:ok, :revoked}` whenever the row merely existed —
  a failed revoke read as success; found by dialyzer, issue #73). And with
  `return_records?: false` even a successful bulk result cannot tell "revoked
  your session" from "matched no row", so it is not the signal either.
  """
  @spec revoke_one(module(), String.t(), String.t()) ::
          {:ok, :revoked} | {:error, :not_found | :revoke_failed}
  def revoke_one(session_mod, session_id, credential_id)
      when is_binary(session_id) and is_binary(credential_id) do
    now = DateTime.utc_now()

    _ =
      session_mod
      |> Ash.Query.filter(
        id == ^session_id and credential_id == ^credential_id and is_nil(revoked_at)
      )
      |> Ash.bulk_update(:revoke, %{revoked_at: now},
        authorize?: false,
        return_records?: false,
        return_errors?: true
      )

    session_mod
    |> Ash.Query.filter(id == ^session_id and credential_id == ^credential_id)
    |> Ash.Query.select([:id, :revoked_at])
    |> Ash.read!(authorize?: false)
    |> case do
      [%{revoked_at: %DateTime{}} | _] -> {:ok, :revoked}
      [_still_live | _] -> {:error, :revoke_failed}
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Revoke every live session belonging to `credential_id` EXCEPT
  `except_session_id` (the "revoke all other sessions" control). Idempotent;
  `:ok` regardless of how many rows matched.
  """
  @spec revoke_others(module(), String.t(), String.t()) :: :ok
  def revoke_others(session_mod, credential_id, except_session_id)
      when is_binary(credential_id) and is_binary(except_session_id) do
    now = DateTime.utc_now()

    session_mod
    |> Ash.Query.filter(
      credential_id == ^credential_id and is_nil(revoked_at) and id != ^except_session_id
    )
    |> Ash.bulk_update!(:revoke, %{revoked_at: now}, authorize?: false, return_errors?: true)

    :ok
  end
end
