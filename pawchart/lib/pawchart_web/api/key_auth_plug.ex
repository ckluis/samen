defmodule PawChartWeb.Api.KeyAuthPlug do
  @moduledoc """
  Resolve the inbound `Authorization: Bearer <api_key>` into an actor and set it on the conn, for the clinic's public
  JSON:API, `/api/help` and `/mcp` (doc §external-surface "two key classes").

  ## The two key classes

  A `Samen.Scopes.Identity.ApiKey` is bound to exactly one of two planes; the same Ash policies and the same
  `Samen.Api.PiiResolution` rule gate both:

    * `:tenant`: org-bound. It reads its own organization's records, vault-routed fields in clear. The actor carries the
      key's `org_id`, so `OrgScope` isolates it to that organization.
    * `:operator`: masked by default. A vault-routed field is omitted unless a live reveal grant covers the subject.

  ## The actor

  `id`, `org_id` and `role` (what the policies read), `:plane` (the masking rule), and `:api_key` (the
  `Samen.Scope.ApiKey` key map whose declared scopes the framework's scope policy enforces). The role is the key's
  `minter_role` capped by the minting membership's CURRENT role; a removed or suspended minter refuses the key.

  ## Digest, not plaintext

  The key row stores only a SHA-256 digest of the key. The presented token is digested the same way and looked up by
  digest (`Samen.Scope.ApiKey.active_query/3`: a revoked or expired key is never resolved), and the match is confirmed
  with `Plug.Crypto.secure_compare/2` over the stored digest.

  Fail closed: a missing, malformed, unknown, revoked or expired key sets NO actor. A lookup that FAILS (the read
  errored, which is not "no such key") is `503` with `Retry-After`, reported once, and the request is halted
  (`Samen.Web.Api.KeyCheckUnavailable`).
  """
  import Plug.Conn

  alias Samen.RowSecurity

  @behaviour Plug

  @doc "The canonical key digest: SHA-256 hex of the raw key material."
  @spec digest(String.t()) :: String.t()
  def digest(raw) when is_binary(raw) do
    :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, raw} <- bearer_token(conn),
         # no organization is known until the key is found (`Samen.RowSecurity`, for an app that has the second lock on)
         {:ok, key_row} <- RowSecurity.across("an API key is found by its digest", fn -> lookup_key(raw) end),
         {:ok, actor} <- RowSecurity.with_org(key_row.org_id, fn -> build_actor(key_row) end) do
      RowSecurity.put_org(actor.org_id)

      touch_last_used(key_row)

      conn
      |> Ash.PlugHelpers.set_actor(actor)
      |> put_private(:samen_api_actor, actor)
    else
      # The key could not be CHECKED (a read failed): 503 + Retry-After, halted; never served, never "bad key".
      :unavailable -> Samen.Web.Api.KeyCheckUnavailable.send(conn)
      # Fail closed: no valid key, no actor.
      _ -> conn
    end
  end

  # --- key resolution ------------------------------------------------------

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> raw | _] when byte_size(raw) > 0 -> {:ok, raw}
      _ -> :error
    end
  end

  defp lookup_key(raw) do
    digest = digest(raw)

    case find_key(digest) do
      {:ok, key_row} ->
        if Plug.Crypto.secure_compare(digest, to_string(key_row.token_digest)), do: {:ok, key_row}, else: :error

      :error ->
        :error

      {:error, :unavailable} ->
        :unavailable
    end
  end

  defp find_key(digest) do
    Samen.Scope.ApiKey.active_query(Samen.Scopes.Identity.ApiKey, digest)
    |> Ash.Query.ensure_selected([:id, :org_id, :plane, :scopes, :minter_role, :membership_id, :token_digest, :expires_at])
    # authz-scope: API-key AUTH-STEP lookup keyed on the unique token digest — no actor/org exists until this row
    # resolves (revoked/expired filtered out; unmatched digest => :error, fail closed)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} ->
        :error

      {:ok, key_row} ->
        {:ok, key_row}

      # A lookup that FAILED is an outage, not "an invalid key": reported once by name, answered 503.
      {:error, error} ->
        Samen.Web.Reads.Guard.report(:pawchart_api_key_lookup, nil, error)
        {:error, :unavailable}
    end
  end

  # The time of last use, stamped through the key's own `:mark_used`. A stamp that fails is reported and changes nothing
  # about the request.
  defp touch_last_used(key_row) do
    key_row
    |> Ash.Changeset.for_update(:mark_used, %{last_used_at: DateTime.utc_now() |> DateTime.truncate(:second)})
    # authz-scope: stamps the key row this request was just authenticated with; no actor exists yet
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _} -> :ok
      {:error, error} -> Samen.Web.Reads.Guard.report(:pawchart_api_key_mark_used, nil, error)
    end
  end

  defp build_actor(key_row) do
    # A key with no or an unknown `minter_role` authorizes nothing (`Samen.Scope.ApiKey.acting_role/1`): refused here,
    # never given a default role.
    with {:ok, _stored} <- Samen.Scope.ApiKey.acting_role(key_row),
         {:ok, mbr} <- load_membership(key_row),
         {:ok, role} <- Samen.Scope.ApiKey.effective_role(key_row, mbr) do
      org_id = to_string(key_row.org_id)

      key = %{id: to_string(key_row.id), org_id: org_id, plane: key_row.plane, scopes: key_row.scopes || %{}, minter_role: role}

      {:ok, %{id: to_string(mbr.user_id), org_id: org_id, role: role, plane: key_row.plane, api_key: key}}
    end
  end

  # The key's minting membership as it is NOW (role and status). A read that FAILED is an outage, not a bad key.
  defp load_membership(key_row) do
    query = Ash.Query.select(Samen.Scopes.Identity.Membership, [:id, :org_id, :user_id, :role, :status])

    # authz-scope: API-key AUTH-STEP load of the key's own minting membership — no actor exists yet
    case Ash.load(key_row, [membership: query], authorize?: false) do
      {:ok, %{membership: %{} = mbr}} ->
        {:ok, mbr}

      {:error, error} ->
        Samen.Web.Reads.Guard.report(:pawchart_api_key_membership_load, nil, error)
        :unavailable

      _ ->
        :error
    end
  end
end
