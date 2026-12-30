defmodule DemoWeb.Api.KeyAuthPlug do
  @moduledoc """
  Resolve the inbound `Authorization: Bearer <api_key>` into a `%Samen.Scope{}`
  actor and set it on the conn (T3.11; doc §external-surface "two key classes").

  ## The two key classes (doc §external-surface)

  An `api_key` is bound to exactly one of two planes; the SAME Ash policy stack gates
  both (the key can never out-reach its actor). This plug reads the plane off the
  persisted `Samen.Scopes.Identity.ApiKey` row and builds the actor accordingly:

    * `:tenant`   — org-bound. Acts as the tenant over its OWN org's data. Reads its
      own org's PII in clear per the tenant's RBAC, with NO operator reveal grant
      (the reveal seam is operator-scoped; it does not sit between a tenant and its
      own records). The actor carries the key's `org_id`, so the org-scope policy
      isolates it to that org — a cross-org request returns zero rows.
    * `:operator` — the control-plane / cross-tenant class. Masked by default: a
      subject's vaulted plaintext is ABSENT (or `••••`) unless an operator reveal
      grant covers it. The actor is flagged `plane: :operator` so the serialization
      masking layer (`DemoWeb.Api.OperatorMask`) strips vaulted fields absent a grant.

  ## The actor shape

  The built actor is the canonical `%Samen.Scope{}` actor map (id/org_id/role) — the
  shape the T3.1 policies already read — PLUS two API-only keys the API layer reads:

    * `:plane`   — `:tenant | :operator` (drives the masking rule).
    * `:api_key` — the `Samen.Scope.ApiKey` key map (org_id/plane/scopes/minter_role),
      so `Samen.Scope.ApiKey.authorized?/4` can enforce the key's declared scopes AND
      the actor ceiling. A key can never out-reach the membership that minted it.

  The actor's `:role` is the key's `minter_role` — the key inherits its minter's rank
  (a viewer-minted key is read-only regardless of its declared scopes; RBAC on the
  resource sees this role).

  ## Digest, not plaintext

  The key row stores only a SHA-256 digest of the key (`key_token_digest`); the raw
  key is shown once at mint and never persisted in clear. This plug digests the
  presented bearer token the same way and looks the row up by digest — a constant
  set of DB reads, no plaintext key at rest.

  Fail closed: a missing/malformed/unknown/revoked key sets NO actor. Downstream, an
  actor-less request hits the org-scope policy's nil-org branch and sees zero rows.

  A key lookup that FAILS (not "no such key": the read errored) is `503` with `Retry-After`, reported once, and the
  request is halted: a good key is never reported as bad during an outage.
  """
  import Plug.Conn

  alias Samen.RowSecurity

  @doc "The canonical key digest — SHA-256 hex of the raw key material."
  @spec digest(String.t()) :: String.t()
  def digest(raw) when is_binary(raw) do
    :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
  end

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, raw} <- bearer_token(conn),
         # no organization is known until the key is found (`Samen.RowSecurity`, for an app that has the second lock on)
         {:ok, key_row} <- RowSecurity.across("an API key is found by its digest", fn -> lookup_key(raw) end),
         {:ok, actor} <- RowSecurity.with_org(key_row.org_id, fn -> build_actor(key_row) end) do
      RowSecurity.put_org(actor.org_id)

      # F3.4 — best-effort last-use stamp (never gates auth, never aborts the request).
      touch_last_used(key_row)

      conn
      |> Ash.PlugHelpers.set_actor(actor)
      # Stash the actor on a private assign too so the masking layer can read the
      # plane without re-resolving the key.
      |> put_private(:samen_api_actor, actor)
    else
      # The key could not be CHECKED (a lookup failed): 503 + Retry-After, halted — never served, never "bad key".
      :unavailable -> unavailable(conn)
      # Fail closed: no valid key → no actor. The org-scope policy denies (nil org).
      _ -> conn
    end
  end

  # demo is API-only (no samen_web dependency), so the 503 is framed here; hosts with samen_web use
  # `Samen.Web.Api.KeyCheckUnavailable`. The body names no key, prefix or digest.
  @retry_after_seconds 5

  defp unavailable(conn) do
    body =
      Jason.encode!(%{
        "errors" => [
          %{
            "status" => "503",
            "code" => "service_unavailable",
            "title" => "Service Unavailable",
            "detail" => "The credential could not be checked right now. It was not judged invalid: retry shortly."
          }
        ],
        "jsonapi" => %{"version" => "1.0"}
      })

    conn
    |> put_resp_header("retry-after", Integer.to_string(@retry_after_seconds))
    |> put_resp_content_type("application/vnd.api+json")
    |> send_resp(503, body)
    |> halt()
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
    now = DateTime.utc_now()

    # Look up the api_key row by digest, unauthorized (this IS the auth step — the
    # key row lookup cannot itself require an actor). A revoked key (revoked_at set)
    # is rejected. F3.4 DENY-ON-READ: an EXPIRED key (expires_at <= now) is likewise
    # never resolved — the row is filtered out at the query, so no actor is built and
    # the request fails closed at the org-scope nil-org branch (defence-in-depth with
    # `Samen.Scope.ApiKey.authorized?/5`, which also refuses an expired key at use).
    Samen.Scope.ApiKey.active_query(Samen.Scopes.Identity.ApiKey, digest, now)
    # `org_id` is not selected by default: the actor's org is checked against the key's own org (`effective_role/2`).
    |> Ash.Query.ensure_selected([:id, :org_id, :plane, :scopes, :minter_role, :membership_id, :expires_at])
    # authz-scope: API-key AUTH-STEP lookup keyed on the SHA-256 digest of a server-minted random token — no actor/org
    # exists until this row resolves (revoked/expired filtered out; unmatched digest => :error; a duplicate digest makes read_one error => :unavailable — both fail closed)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> :error
      {:ok, key_row} -> {:ok, key_row}
      # A lookup that FAILED is an outage, not "an invalid key": report once (value-free) and answer 503.
      {:error, error} ->
        Samen.Observability.Failure.report(:demo_api_key_lookup, nil, error)
        :unavailable
    end
  end

  # F3.4 — stamp last_used_at via the least-privilege `:mark_used` action. Best-effort:
  # a failure here NEVER affects the resolved actor or the request outcome.
  defp touch_last_used(key_row) do
    key_row
    |> Ash.Changeset.for_update(:mark_used, %{
      last_used_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })
    # authz-scope: stamps the key row this request was just authenticated with; no actor exists yet
    |> Ash.update(authorize?: false)

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp build_actor(key_row) do
    # The membership that minted this key carries (user_id, org_id, role). Load it to
    # resolve the actor's org boundary — selecting the attributes we read so they are
    # not %Ash.NotLoaded{}. The key's own `plane`/`scopes`/`minter_role` come off the
    # key row.
    membership_query =
      Samen.Scopes.Identity.Membership
      |> Ash.Query.select([:id, :org_id, :user_id, :role, :status])

    case Ash.load(key_row, [membership: membership_query], authorize?: false) do
      {:ok, %{membership: %{} = mbr} = key_row} ->
        # A key with no/unknown `minter_role` authorizes nothing (`Samen.Scope.ApiKey.acting_role/1`):
        # refuse it here rather than build an actor with `role: nil` that an OrgScope-only resource serves.
        # The role is then capped by the minting membership's CURRENT role; a removed/suspended
        # membership refuses the key (`Samen.Scope.ApiKey.effective_role/2`).
        with {:ok, _stored} <- Samen.Scope.ApiKey.acting_role(key_row),
             {:ok, role} <- Samen.Scope.ApiKey.effective_role(key_row, mbr) do
          org_id = fetch(mbr, [:org_id, :mbs_org_id])
          user_id = fetch(mbr, [:user_id, :mbs_user_id])

          key = %{
            id: to_string(key_row.id),
            org_id: org_id,
            plane: key_row.plane,
            scopes: key_row.scopes || %{},
            minter_role: role,
            # F3.4 — carry expiry so the use-time gate can also refuse an expired key
            # (defence-in-depth over the deny-on-read query).
            expires_at: Map.get(key_row, :expires_at)
          }

          actor = %{
            id: user_id,
            org_id: org_id,
            role: role,
            plane: key_row.plane,
            api_key: key
          }

          {:ok, actor}
        end

      {:error, error} ->
        Samen.Observability.Failure.report(:demo_api_key_membership_load, nil, error)
        :unavailable

      _ ->
        :error
    end
  end

  defp fetch(source, keys) do
    Enum.find_value(keys, fn k ->
      if is_map(source) and Map.has_key?(source, k), do: Map.get(source, k)
    end)
  end
end
