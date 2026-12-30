defmodule Samen.Reveal.Grants do
  @moduledoc """
  The reveal-grant model (T1.6; doc §control "'Time-boxed' is a built mechanism,
  not an adjective"; D6). This is what the `Samen.Reveal.Grant` seam consults for
  operator-class actors.

  ## Lifecycle

    1. `request/1` — a requestor files a `RevealRequest` (subject, reason,
       scope). Grants nothing on its own; writes a `requested` audit row.
    2. `approve/2` — a DISTINCT party approves the request. This writes a
       `RevealGrant` with a bounded `expires_at` AND enqueues the
       `AutoRevokeWorker` (scheduled at `expires_at`) **in the same transaction**
       (clause (d)). Self-approval is refused at the POLICY layer here AND at the
       DB layer by the `rvg_distinct_party` CHECK (clause (b)).
    3. reveal reads consult `active?/2` — which DENIES the moment
       `now() > expires_at`, even if the row is never cleaned up (clause (c):
       deny on read, not on cleanup), and denies if `revoked_at` is set.
    4. `AutoRevokeWorker` flips `revoked_at` at `expires_at` (reconciliation, not
       the safety mechanism).

  ## The `reason` free-text is a NON-shreddable plaintext channel (F4.3)

  The requestor-authored `reason` on a `RevealRequest` is **plaintext metadata**: it is
  stored on `rvr_reveal_request` and copied into the `requested` audit `detail`. A subject
  crypto-shred does NOT erase it (a DEK destruction cannot reach a plaintext column;
  the audit chain deliberately preserves the detail token — ADR-002 §2.5). So the
  "who it was about becomes unrecoverable" guarantee holds for the vaulted PII but NOT
  for whatever a requestor freely typed here. `request/1` runs
  `Samen.PiiReasonScan.check/2` (email/SSN/phone value-shape scan, fail-closed REJECT) at
  the write boundary and refuses a PII-shaped reason with `{:error, {:pii_shaped_reason,
  shape}}` before any row lands. Best-effort belt, not a taint proof; the load-bearing
  control is the human convention "reasons name the ticket, not the person."

  ## No renew-in-place (clause (e))

  There is NO function here that mutates a grant's `expires_at`. `revoke/2` only
  sets `revoked_at`. Re-access requires a fresh `request/1` + `approve/2`, which
  writes a NEW grant. `attempt_extend/2` exists ONLY so the red-path test can
  prove that extending a grant's window fails.

  ## Configuration

      config :samen_core, :reveal_grant_repo, MyApp.Repo
      # Default reveal window (minutes). Bounded default per clause (a).
      config :samen_core, :reveal_grant_default_window_minutes, 15

  ## Operator-class actors

  `Samen.Reveal.Grants` implements `Samen.Reveal.Grant`. Wire it via
  `config :samen_core, :reveal_grant, Samen.Reveal.Grants`. `granted?/1`
  interprets the context actor as operator-class: it looks for an ACTIVE,
  unexpired, distinct-party grant for `(actor, subject_id)` and returns `true`
  only then. Any missing/expired/revoked/self-approved grant returns `false` —
  fail closed.
  """

  alias Samen.Reveal.{RevealRequest, RevealGrant, RevealAudit, AutoRevokeWorker}
  alias Samen.Reveal.Context
  alias Samen.RowSecurity

  import Ecto.Query, only: [from: 2]

  @behaviour Samen.Reveal.Grant

  @default_window_minutes 15

  # ==========================================================================
  # Configuration helpers
  # ==========================================================================

  @doc "The Ecto repo backing the grant model. Configure via `:reveal_grant_repo`."
  @spec repo() :: module()
  def repo do
    Samen.Repo.configured!([:reveal_grant_repo], "Samen.Reveal.Grants")
  end

  @doc """
  The default reveal window in minutes (bounded default per clause (a)).
  Configure via `:reveal_grant_default_window_minutes`; defaults to 15.
  """
  @spec default_window_minutes() :: pos_integer()
  def default_window_minutes do
    Application.get_env(:samen_core, :reveal_grant_default_window_minutes, @default_window_minutes)
  end

  # ==========================================================================
  # 1. Request
  # ==========================================================================

  @doc """
  File a reveal request. Grants nothing on its own. Writes a `requested` audit
  row. Returns `{:ok, %RevealRequest{}}`.

  Required: `:subject_id`, `:requestor_id`, `:reason`. Optional: `:resource`,
  `:action`, `:repo` (defaults to the configured repo).
  """
  @spec request(map()) :: {:ok, RevealRequest.t()} | {:error, term}
  def request(attrs) do
    r = Map.get(attrs, :repo, repo())
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    with :ok <- Samen.PiiReasonScan.check(attrs[:reason], "reveal-request reason") do
      do_request(r, attrs, now)
    end
  end

  # F4.3: the reveal-request `reason` is a NON-shreddable plaintext channel (ADR-002
  # §2.5) — it lands in `rvr_reveal_request` and flows into the `requested` audit
  # `detail`. Reject a reason that is *itself* an email/SSN/phone value shape BEFORE any
  # write (fail-closed default), so subject PII never enters a channel a later
  # crypto-shred cannot reach.
  defp do_request(r, attrs, now) do
    org_id = cast_org(attrs[:org_id])

    RowSecurity.with_org(org_id, fn ->
      changeset =
        %RevealRequest{}
        |> Ecto.Changeset.cast(
          %{
            subject_id: fetch!(attrs, :subject_id),
            requestor_id: fetch!(attrs, :requestor_id),
            reason: fetch!(attrs, :reason),
            resource: attrs[:resource] && to_string(attrs[:resource]),
            action: attrs[:action] && to_string(attrs[:action]),
            status: "pending",
            # The org the engine approval below is filed under, persisted so a queue read can find the request again
            # and re-open a missing approval. A value that is not a UUID is no org the engine could file under either
            # (its `org_id` is a uuid), so it stays NULL rather than failing the request (T35: never blocks).
            org_id: org_id,
            inserted_at: now,
            updated_at: now
          },
          [:subject_id, :requestor_id, :reason, :resource, :action, :status, :org_id, :inserted_at, :updated_at]
        )
        |> Ecto.Changeset.validate_required([:subject_id, :requestor_id, :reason])

      # Atomic with its audit entry: a request the chain never saw is not recorded (the audit is `strict`).
      persisted =
        r.transaction(fn ->
          with {:ok, req} <- r.insert(changeset),
               {:ok, _} <-
                 write_audit(
                  r,
                  %{
                  event: "requested",
                  subject_id: req.subject_id,
                  actor_id: req.requestor_id,
                  request_id: req.id,
                  detail: req.reason,
                  # PP-11 (T150): ride the SUBJECT'S TENANT org chain, so the "who requested to unmask what,
                  # when, why" event is visible on THAT tenant's `Settings.SecurityLive` ledger. The org is the
                  # request's STORED one (canonical UUID), the same value `approve` and `revoke` read back, so
                  # the three events share one chain however the caller spelled the org. A request with no org
                  # falls to the reserved `__global__` operator chain (`write_audit/2` / ADR-002 §2.1).
                  org_id: req.org_id
                },
                  strict: true
                )  do
            req
          else
            {:error, reason} -> r.rollback(reason)
          end
        end)

      with {:ok, req} <- persisted do
        # T35 §4.7: additionally open a `pii_reveal` Approval through the T34 engine —
        # dual truth, per the ADR. The `RevealRequest` row (just written above) STAYS the
        # domain intent record; this is a best-effort parallel governance record so an
        # approval surface can see the pending decision even before `approve/2` is called.
        # Never blocks/fails the reveal request itself: an unwired host, an unregistered
        # kind, or any other engine hiccup here must not regress `request/1`'s pre-T35
        # contract (RevealRequest write + `requested` audit, unconditionally).
        _ = open_engine_approval(req, attrs[:org_id], r, [])

        {:ok, req}
      end
    end)
  end

  defp cast_org(org_id) when is_binary(org_id) do
    case Ecto.UUID.cast(org_id) do
      {:ok, uuid} ->
        uuid

      :error ->
        # No org the engine could file under (its `org_id` is a uuid): the request is stored without one, and that is
        # said now, by name, instead of being found later by `mix samen.verify.reveal_orgs`. The value stays out of
        # the report.
        Samen.Observability.Failure.report_write(:reveal_request_org_uncastable, nil, :not_a_uuid)
        nil
    end
  end

  defp cast_org(_), do: nil

  # Opens the `pii_reveal` approval of `req`, once, and only while the request is still undecided. The whole step runs
  # under a row lock on the request (`lock_request/2`, `FOR UPDATE`), the SAME lock every decision takes
  # (`route_through_engine/4`, `deny/2`, `do_approve/4`, the handler's reject/cancel hooks): a request is either decided
  # before this step looks (its `rvq_status` is terminal: nothing is opened) or after it has finished (the decision
  # finds the approval it opened). Inside the lock: status still `pending` AND no approval of the request in ANY state,
  # else nothing is opened.
  #
  # `{:ok, :created}` = it opened one; `{:ok, :skipped}` = nothing to open (the request is decided or gone, an approval
  # already exists, or the host has no engine); `{:error, _}` = it could not be opened, already reported by name.
  defp open_engine_approval(%RevealRequest{} = req, org_id, r, wiring) do
    result =
      r.transaction(fn ->
        case open_if_undecided(req, org_id, r, wiring) do
          {:ok, outcome} -> outcome
          {:error, reason} -> r.rollback(reason)
        end
      end)

    case result do
      {:ok, outcome} ->
        {:ok, outcome}

      # an unwired host has no engine: the RevealRequest row alone is the record (documented above)
      {:error, :no_approvals_module} ->
        {:ok, :skipped}

      # Any other failure leaves the request WITHOUT its pending approval. The request itself stands (its row and
      # `requested` audit are already committed). The approver queue (`pending_for_org_result/2`, and so
      # `RevealApprovalsLive`) lists ENGINE approvals, so the request carries its org (`rvq_org_id`) and every queue
      # read of that org re-opens a missing approval (`recover_orphans/3`) before it lists. The failure is reported
      # here by name; a queue read that still cannot open one says so in its result (`{:partial, rows, n}`).
      {:error, reason} ->
        Samen.Observability.Failure.report_write(:reveal_open_engine_approval, org_id, reason)
        {:error, reason}
    end
  rescue
    e ->
      Samen.Observability.Failure.report_write(:reveal_open_engine_approval, org_id, e)
      {:error, e}
  end

  defp open_if_undecided(req, org_id, r, wiring) do
    case lock_request(r, req.id) do
      # the lane the approval would be filed in must be the request's own: a request that carries an org is never
      # opened in another org's lane (one with no org is opened wherever it was filed)
      %RevealRequest{status: "pending", org_id: row_org} = locked when not is_nil(row_org) ->
        if Ecto.UUID.cast(org_id) == {:ok, row_org}, do: open_pending(locked, org_id, wiring), else: {:ok, :skipped}

      %RevealRequest{status: "pending"} = locked ->
        open_pending(locked, org_id, wiring)

      # decided (or cancelled): there is no approval to open
      %RevealRequest{} ->
        {:ok, :skipped}

      # the row is gone
      nil ->
        {:ok, :skipped}
    end
  end

  defp open_pending(%RevealRequest{} = req, org_id, wiring) do
    ref = Samen.Reveal.ApprovalHandler.subject_ref(req)

    with {:ok, opened} <- Samen.Approvals.subject_refs_with_approval(org_id, "pii_reveal", [ref], wiring) do
      if ref in opened, do: {:ok, :skipped}, else: request_engine_approval(req, org_id, wiring)
    end
  end

  defp request_engine_approval(req, org_id, wiring) do
    result =
      Samen.Approvals.request(
        %{
          # PP-11: carry the target tenant org onto the parallel `pii_reveal` approval so its
          # governance-audit rows (approval_requested/approved) also ride the TENANT chain, not
          # `__global__`. Nil preserves the pre-PP-11 org-less operator-chain behavior.
          org_id: org_id,
          kind: "pii_reveal",
          subject_ref: Samen.Reveal.ApprovalHandler.subject_ref(req),
          requested_by: req.requestor_id,
          # a recovered approval keeps the request's own time, so the queue shows (and orders) it by when it was filed
          requested_at: req.inserted_at
        },
        wiring
      )

    case result do
      {:ok, _approval} -> {:ok, :created}
      {:error, _} = err -> err
    end
  end

  # The row lock every reveal decision and every approval open takes, held to the end of the surrounding transaction
  # (callers run it inside `r.transaction/1`).
  defp lock_request(r, request_id) do
    r.one(from(q in RevealRequest, where: q.id == ^request_id, lock: "FOR UPDATE"))
  end

  # Postgres aborting a decision on the request lock (`lock_not_available`: a lock timeout; `deadlock_detected`) is a
  # decision that did NOT happen, not a crash: the transaction already rolled back whole, so it is reported by name and
  # answered `{:error, :unavailable}`. Matched on the structured error code only, and never retried; any other error
  # keeps raising.
  defp reporting_lock_abort(org_id, fun) do
    fun.()
  rescue
    e in Postgrex.Error ->
      case e do
        %Postgrex.Error{postgres: %{code: code}} when code in [:lock_not_available, :deadlock_detected] ->
          Samen.Observability.Failure.report_write(:reveal_decision_lock, org_id, code)
          {:error, :unavailable}

        _ ->
          reraise e, __STACKTRACE__
      end
  end

  # Under the lock: `:ok` while the request is still pending, else why not.
  defp lock_pending(r, request_id) do
    case lock_request(r, request_id) do
      %RevealRequest{status: "pending"} -> :ok
      %RevealRequest{} -> {:error, :not_pending}
      nil -> {:error, :request_not_found}
    end
  end

  # A grant for this request is the strongest record that it was decided (access was given). A request that still says
  # `pending` next to a grant (a legacy row whose records disagreed, a decision by a node that predates `rvq_status`)
  # is NOT given a second grant: `{:error, :already_granted}`, under the request's lock, and nothing is closed or
  # rewritten on the way.
  defp refuse_existing_grant(r, request_id) do
    if r.exists?(from(g in RevealGrant, where: g.request_id == ^request_id)),
      do: {:error, :already_granted},
      else: :ok
  end

  @doc false
  # Marks the request as decided (`"denied"` / `"cancelled"`) in the SAME transaction as the decision on its approval
  # (the registered handler's `on_reject/2` / `on_cancel/2`). Under the request's row lock; only a still-`pending`
  # request is changed, so a decision never overwrites an earlier one. A request that is gone is nothing to mark.
  @spec close_request(module(), String.t(), String.t()) :: :ok
  def close_request(r, request_id, status) when status in ["denied", "cancelled"] do
    case lock_request(r, request_id) do
      %RevealRequest{status: "pending"} -> mark_decided(r, request_id, status)
      # already decided by an earlier decision: that one stands
      %RevealRequest{} -> :ok
      # no such request: nothing to mark
      nil -> :ok
    end
  end

  defp mark_decided(r, request_id, status) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {1, _} =
      r.update_all(from(q in RevealRequest, where: q.id == ^request_id and q.status == "pending"),
        set: [status: status, updated_at: now]
      )

    :ok
  end

  # ==========================================================================
  # 2. Approve — DISTINCT-party, same-tx auto-revoke enqueue
  # ==========================================================================

  @doc """
  Approve a `RevealRequest` as a DISTINCT party (`granted_by`). Writes a
  `RevealGrant` AND enqueues the `AutoRevokeWorker` (scheduled at `expires_at`)
  in the SAME transaction (clause (d)).

  Distinct-party is enforced at BOTH layers (clause (b)):
    * POLICY: this function refuses `{:error, :self_approval}` before touching
      the DB when `granted_by == request.requestor_id`.
    * DB: the `rvg_distinct_party` CHECK constraint would reject the insert
      even if this policy check were bypassed.

  Options:
    * `:window_minutes` — override the bounded default window.
    * `:repo` — override the configured repo.

  Returns `{:ok, %RevealGrant{}}` or `{:error, reason}`. On error, NOTHING is
  written and no job is enqueued (the whole multi rolls back).
  """
  @spec approve(RevealRequest.t() | binary(), map()) ::
          {:ok, RevealGrant.t()} | {:error, term}
  def approve(request_or_id, opts \\ %{})

  def approve(%RevealRequest{} = req, opts) do
    granted_by = fetch!(opts, :granted_by)
    r = Map.get(opts, :repo, repo())

    case request_org(req, Map.get(opts, :org_id), opts) do
      {:ok, org_id} -> approve_in_org(req, granted_by, Map.put(opts, :org_id, org_id), r)
      {:error, _} = refused -> refused
    end
  end

  def approve(request_id, opts) when is_binary(request_id) do
    r = Map.get(opts, :repo, repo())

    case r.get(RevealRequest, request_id) do
      nil -> {:error, :request_not_found}
      %RevealRequest{} = req -> approve(req, opts)
    end
  end

  # The org of a decision is the request's own (`rvq_org_id`), never the caller's word: a caller that names one must
  # name that one (`{:error, :org_mismatch}`), and every event of the request then rides the one chain.
  defp request_org(%RevealRequest{org_id: own} = req, named, opts) do
    cond do
      is_nil(named) ->
        {:ok, own}

      own != nil and Ecto.UUID.cast(named) == {:ok, own} ->
        {:ok, own}

      # a request filed with no stored org (a legacy row) can be decided by a caller naming an org only when that
      # org already holds the engine approval for this very request: the caller's word alone never picks the org
      own == nil and match?({:ok, _}, Ecto.UUID.cast(named)) ->
        {:ok, canonical} = Ecto.UUID.cast(named)

        if approval_in_org?(req, canonical, opts) do
          Samen.Observability.Failure.report_write(:reveal_approve_org, canonical, :request_without_org)
          {:ok, canonical}
        else
          {:error, :org_mismatch}
        end

      true ->
        {:error, :org_mismatch}
    end
  end

  # Does `org` hold an engine approval (any state) for this request's subject ref? An unwired or unreadable
  # approvals store answers no: the org is not taken on trust.
  defp approval_in_org?(%RevealRequest{} = req, org, opts) do
    ref = Samen.Reveal.ApprovalHandler.subject_ref(req)

    case Samen.Approvals.subject_refs_with_approval(org, "pii_reveal", [ref], wiring_opts(opts)) do
      {:ok, refs} -> MapSet.member?(refs, ref)
      {:error, _} -> false
    end
  end

  # Under the request's lock, in the decision transaction: a request filed with no org takes the org its approval
  # was decided in (R4-1: the approval must exist there; the org is then stored on the request so revoke, the sweep
  # and the chain all read it), and a stored org is never replaced.
  defp adopt_request_org(r, %RevealRequest{} = req, opts) do
    named = canonical_org(Map.get(opts, :org_id))
    stored = r.one(from(q in RevealRequest, where: q.id == ^req.id, select: q.org_id))

    cond do
      is_nil(named) or named == stored ->
        :ok

      stored != nil ->
        {:error, :org_mismatch}

      not match?({:ok, _}, Ecto.UUID.cast(named)) ->
        {:error, :org_mismatch}

      not approval_in_org?(req, named, opts) ->
        {:error, :org_mismatch}

      true ->
        {1, _} = r.update_all(from(q in RevealRequest, where: q.id == ^req.id and is_nil(q.org_id)), set: [org_id: named])
        :ok
    end
  end

  defp canonical_org(nil), do: nil

  defp canonical_org(org) do
    case Ecto.UUID.cast(org) do
      {:ok, canonical} -> canonical
      :error -> org
    end
  end

  defp approve_in_org(req, granted_by, opts, r) do
    # POLICY-LAYER distinct-party check (clause (b), layer 1). The DB CHECK is
    # layer 2 and would also reject a self-approval insert.
    if granted_by == req.requestor_id do
      write_audit(r, %{
        event: "denied",
        subject_id: req.subject_id,
        actor_id: granted_by,
        request_id: req.id,
        detail: "self-approval refused (policy layer)"
      })

      {:error, :self_approval}
    else
      route_through_engine(req, granted_by, opts, r)
    end
  end

  # ==========================================================================
  # T35 §4.7 — route the happy path through the T34 approvals engine.
  # ==========================================================================

  # Opens (fetches-or-creates, idempotent) the `pii_reveal` Approval for this request and
  # decides it through `Samen.Approvals.approve/3`. The registered handler
  # (`Samen.Reveal.ApprovalHandler`) runs `do_approve/4` (below) INSIDE the engine's
  # decision transaction, so the T34 guarantees (exactly-once by state machine,
  # distinct-party incl. the T34-F1 null-approver refusal, same-tx handler+audit) now
  # apply to reveal. `window_minutes` is NOT persisted on the approval row (§4.4,
  # no-persisted-inputs) — it rides the synchronous `opts` keyword list into `ctx.opts`,
  # the same call-time value the pre-T35 inline path always used.
  #
  # An UNWIRED host (`{:error, :no_approvals_module}`, e.g. no `pii_reveal` registration
  # yet — the per-host sweep residual, ADR-040 §4.7 item 4) falls back to the ORIGINAL
  # inline `do_approve/4` call, preserving exact pre-migration behavior rather than
  # regressing a host that has not adopted the engine. Reveal's own distinct-party
  # enforcement (policy above + the `rvg_distinct_party` DB CHECK) still fully applies on
  # that fallback path — "unwired" never means "single-party grant slips through", it
  # only means the T34-specific guarantees (exactly-once machine, T34-F1) are not yet
  # layered on top for that host.
  defp route_through_engine(req, granted_by, opts, r) do
    approval_attrs = %{
      # PP-11: the approval carries the target tenant org (idempotent with the request-time
      # open above), so the engine's approval_approved chain row rides the TENANT chain.
      org_id: Map.get(opts, :org_id),
      kind: "pii_reveal",
      subject_ref: Samen.Reveal.ApprovalHandler.subject_ref(req),
      requested_by: req.requestor_id
    }

    engine_opts = [
      window_minutes: Map.get(opts, :window_minutes, default_window_minutes()),
      # Rides into `ctx.opts` → `do_approve/4` (via the ApprovalHandler) so the granted-side
      # audit is tenant-attributed on BOTH the engine path and the no_approvals_module
      # fallback below (which passes `opts` straight through).
      org_id: Map.get(opts, :org_id)
    ]

    # One transaction under the request's row lock: the open of the approval and its decision see (and leave) the
    # request pending-or-decided, never half way. A request that is no longer `pending` is refused (`:not_pending`)
    # BEFORE an approval is opened for it, so a decided request is never given a second approval to approve.
    result =
      reporting_lock_abort(Map.get(opts, :org_id), fn ->
        r.transaction(fn ->
          with :ok <- lock_pending(r, req.id),
               {:ok, grant} <- decide_through_engine(approval_attrs, req, granted_by, engine_opts, opts, r) do
            grant
          else
            {:error, reason} -> r.rollback(reason)
          end
        end)
      end)

    case result do
      {:ok, grant} -> {:ok, grant}
      {:error, _reason} = err -> err
    end
  end

  defp decide_through_engine(approval_attrs, req, granted_by, engine_opts, opts, r) do
    with {:ok, approval} <- Samen.Approvals.request(approval_attrs, wiring_opts(opts)),
         {:ok, _decided, meta} <- Samen.Approvals.approve(approval.id, granted_by, engine_opts ++ wiring_opts(opts)) do
      {:ok, r.get!(RevealGrant, meta.grant_id)}
    else
      {:error, :no_approvals_module} ->
        do_approve(req, granted_by, opts, r)

      {:error, _reason} = err ->
        err
    end
  end

  # Only the engine wiring a caller can pass (the tests do): the approval store the engine reads and writes.
  defp wiring_opts(opts) when is_map(opts), do: opts |> Map.take([:approval_resource]) |> Map.to_list()

  @doc false
  # Public (not private) so `Samen.Reveal.ApprovalHandler.on_approve/2` — the registered
  # T34 engine handler for kind "pii_reveal" — can invoke this EXACT Multi body inside the
  # engine's decision transaction (§4.7 item 2). Behavior is UNCHANGED from the pre-T35
  # inline call: same grant insert + `granted` audit + same-tx auto-revoke enqueue.
  @spec do_approve(RevealRequest.t(), term(), map(), module()) ::
          {:ok, RevealGrant.t()} | {:error, term()}
  def do_approve(req, granted_by, opts, r) do
    window = Map.get(opts, :window_minutes, default_window_minutes())
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    expires_at = DateTime.add(now, window * 60, :second)

    grant_id = Ecto.UUID.generate()

    grant_attrs = %{
      id: grant_id,
      request_id: req.id,
      subject_id: req.subject_id,
      requestor_id: req.requestor_id,
      granted_by: granted_by,
      reason: req.reason,
      resource: req.resource,
      action: req.action,
      expires_at: expires_at,
      inserted_at: now,
      updated_at: now
    }

    # SAME-TX ENQUEUE (clause (d)): the grant INSERT, the audit INSERT, and the
    # Oban job enqueue all ride ONE Ecto.Multi / ONE transaction. If any step
    # fails (e.g. the DB CHECK rejects a self-approval that slipped past the
    # policy check), the whole thing rolls back — no grant, no audit, NO job.
    multi =
      Ecto.Multi.new()
      # The request's row lock, then its status: a request that is no longer `pending` (decided by anyone, on any
      # path) mints no grant, so a second approval of one request is refused (`:not_pending`) and rolls back with
      # everything else. The same lock serialises this against an approval open (`open_engine_approval/4`) and a deny.
      |> Ecto.Multi.run(:request, fn multi_repo, _changes ->
        with :ok <- lock_pending(multi_repo, req.id),
             :ok <- refuse_existing_grant(multi_repo, req.id),
             :ok <- adopt_request_org(multi_repo, req, opts),
             do: {:ok, :locked}
      end)
      |> Ecto.Multi.insert(:grant, grant_changeset(grant_attrs))
      # PP-13 (B6 residual close): route the approve-moment `granted` event through
      # `write_audit/2` with the TENANT `org_id` (like `requested` and `revoked` do), so the approval lands on the
      # tenant's OWN audit chain and shows on `Settings.SecurityLive`'s "Reveal access" ledger (via
      # `AuditChain.reveal_events_for_org/2`, which filters `grant_lifecycle`). The prior
      # inline `audit_changeset` insert wrote ONLY the `rvl_reveal_audit` row — never the
      # chain — so the moment PII was authorized to unmask was invisible to the tenant.
      # Still in the SAME transaction (a `Multi.run` on the multi's repo), so the same-tx
      # + rollback guarantee (clause (d)) is preserved: a chain-write error aborts the grant.
      |> Ecto.Multi.run(:audit, fn multi_repo, _changes ->
        write_audit(
          multi_repo,
          %{
            event: "granted",
            subject_id: req.subject_id,
            actor_id: granted_by,
            request_id: req.id,
            grant_id: grant_id,
            org_id: req.org_id || canonical_org(Map.get(opts, :org_id)),
            detail: "expires_at=#{DateTime.to_iso8601(expires_at)}"
          },
          strict: true
        )
      end)
      # the request records its own decision in the SAME transaction (`rvq_status`), so "decided" is a fact of the
      # request row, not something inferred from the approvals table
      |> Ecto.Multi.run(:decided, fn multi_repo, _changes -> {:ok, mark_decided(multi_repo, req.id, "approved")} end)
      |> Oban.insert(:auto_revoke, AutoRevokeWorker.new(%{grant_id: grant_id},
        scheduled_at: expires_at
      ))

    case r.transaction(multi) do
      {:ok, %{grant: grant}} -> {:ok, grant}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  # ==========================================================================
  # PP-13 — the tenant APPROVER surface: org-scoped pending read + deny
  # ==========================================================================

  @doc """
  The PENDING operator reveal-requests awaiting a tenant approver's decision for `org_id`
  (PP-13). ORG-SCOPED via `Samen.Approvals.list_pending/3` — only `org_id`'s pending
  `pii_reveal` approvals; a different org's pending requests never appear.

  Each row is enriched with its governed `RevealRequest` facts so the approver surface can
  show WHO (the requesting operator) wants to unmask WHICH FIELD (`resource`/`action`) of
  WHICH SUBJECT (`subject_id`) and WHY (`reason`) — **METADATA ONLY**. It deliberately does
  NOT resolve or carry the plaintext VALUE being requested (no vault read, no `vt_*` token):
  the value is exactly what the approver is deciding whether to unmask, so rendering it would
  defeat the control. `subject_id` is the subject's opaque UUID (a token, not plaintext PII);
  `reason` is the operator-authored, PiiReasonScan-gated ticket text (never a PII value).

  Returns a list of maps `%{approval_id, request_id, org_id, subject_id, requestor_id,
  reason, resource, action, requested_at}`, oldest-first. Honest-empty (`[]`) on an unwired
  host; a FAILED read raises (it used to read as `[]`, "nothing awaiting approval"). Surfaces that can
  render an outage use `pending_for_org_result/2`.
  """
  @spec pending_for_org(String.t(), keyword()) :: [map()]
  def pending_for_org(org_id, opts \\ []) do
    case pending_for_org_result(org_id, opts) do
      {:ok, rows} -> rows
      {:partial, _rows, n} -> raise RuntimeError, "#{n} pending reveal request(s) could not be surfaced: not a complete list"
      {:error, reason} -> raise RuntimeError, "the pending reveal requests could not be read (#{inspect(reason)}): not an empty list"
    end
  end

  @doc """
  Tagged sibling of `pending_for_org/2`: `{:ok, rows}` — an EMPTY list is the honest "nothing
  pending" (and an unwired host, `:no_approvals_module`, is an honest empty too) — or
  `{:error, :unavailable}` when the read itself FAILED (a DB error, a raise, an orphan scan that could not run). A
  screen uses this to show "could not load" instead of a false-clean "No pending reveal requests".

  `{:partial, rows, n}` when the list is real but INCOMPLETE: `n` pending requests of this org have no approval and
  re-opening it failed (each reported by name). A screen shows `rows` and says `n` request(s) could not be shown; it
  never treats a partial list as complete. `pending_for_org/2` raises on it.
  """
  @spec pending_for_org_result(String.t(), keyword()) ::
          {:ok, [map()]} | {:partial, [map()], pos_integer()} | {:error, :unavailable}
  def pending_for_org_result(org_id, opts \\ []) do
    r = Keyword.get(opts, :repo, repo())

    # A request whose engine approval failed to open is invisible to the list below (it lists ENGINE approvals), so the
    # org's missing approvals are re-opened first. If the scan for them failed, the list could silently omit a pending
    # request: the queue is then unavailable, never a list that claims to be complete.
    with {:ok, unrecovered} <- recover_orphans(org_id, r, opts),
         {:ok, approvals} <- Samen.Approvals.list_pending(org_id, "pii_reveal", opts) do
      rows =
        approvals
        |> Enum.map(&enrich_pending(&1, r))
        |> Enum.reject(&is_nil/1)

      # A request whose approval could not be re-opened is a pending request this list does not show: say so, never
      # `{:ok, rows}` as if the queue were complete.
      if unrecovered == 0, do: {:ok, rows}, else: {:partial, rows, unrecovered}
    else
      {:error, :no_approvals_module} ->
        {:ok, []}

      {:error, :orphan_scan_unavailable} ->
        {:error, :unavailable}

      {:error, reason} ->
        Samen.Observability.Failure.report(:reveal_pending_for_org, org_id, reason)
        {:error, :unavailable}
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:reveal_pending_for_org, org_id, e)
      {:error, :unavailable}
  end

  # How far back, and how many requests, one queue read looks at when it hunts for a request with no engine approval.
  # A request is only ever orphaned by an open that failed at filing time, so the scan is a bounded look at the org's
  # RECENT requests (newest first, `(rvq_org_id, rvq_inserted_at, rvq_id)` serves it), not a read of its whole history
  # on every render. A scan that fills its limit says so (reported once per read): older requests are not claimed seen.
  @orphan_window_days 14
  @orphan_scan_limit 200

  @doc false
  def orphan_scan_limit, do: @orphan_scan_limit

  # Re-opens, for `org_id`, the `pii_reveal` approval of every recent request that is still `pending` and has NO
  # approval in any state. Returns `{:ok, n}`, `n` = the requests whose re-open FAILED (each reported by name by
  # `open_engine_approval/4`; the caller says so in its result), or `{:error, :orphan_scan_unavailable}` when the scan
  # itself could not run (reported). A request that is decided is never touched: it is not `pending`, and the re-open
  # re-checks that under the request's row lock (`open_engine_approval/4`), so a request decided after the scan read it
  # is skipped too. `Approvals.request/2` is idempotent on the pending-approval unique index.
  defp recover_orphans(org_id, r, opts) when is_binary(org_id) do
    with {:ok, org} <- Ecto.UUID.cast(org_id),
         {:ok, orphans} <- orphan_candidates(org, r, opts) do
      {:ok, Enum.count(orphans, &(reopen_orphan(&1, org, r, opts) == :failed))}
    else
      # not a UUID: no org the engine could hold an approval for, so nothing to recover
      :error -> {:ok, 0}
      {:error, :orphan_scan_unavailable} = unavailable -> unavailable
    end
  end

  defp recover_orphans(_org_id, _r, _opts), do: {:ok, 0}

  @doc false
  # The scan half of the recovery (public so a test can run the scan, change the world, and then run the re-opens, the
  # interleaving no single-process call can reach): the org's pending requests of the last `@orphan_window_days` days
  # (newest first, at most `@orphan_scan_limit`) that have no approval in any state, as of this read.
  @spec orphan_candidates(String.t(), module(), keyword()) :: {:ok, [RevealRequest.t()]} | {:error, :orphan_scan_unavailable}
  def orphan_candidates(org, r, opts) do
    cutoff = opts |> Keyword.get(:now, DateTime.utc_now()) |> DateTime.add(-@orphan_window_days * 86_400, :second)

    requests =
      r.all(
        from(q in RevealRequest,
          where: q.org_id == ^org and q.status == "pending" and q.inserted_at >= ^cutoff,
          order_by: [desc: q.inserted_at, desc: q.id],
          limit: ^@orphan_scan_limit
        )
      )

    if length(requests) >= @orphan_scan_limit do
      Samen.Observability.Failure.report(:reveal_orphan_scan, org, :bounded)
    end

    refs = Enum.map(requests, &Samen.Reveal.ApprovalHandler.subject_ref/1)

    # nothing filed recently: nothing to look up (and no approvals read to fail on its behalf)
    case if(refs == [], do: {:ok, MapSet.new()}, else: Samen.Approvals.subject_refs_with_approval(org, "pii_reveal", refs, opts)) do
      {:ok, opened} ->
        {:ok, Enum.reject(requests, &(Samen.Reveal.ApprovalHandler.subject_ref(&1) in opened))}

      {:error, :no_approvals_module} ->
        {:ok, []}

      {:error, reason} ->
        Samen.Observability.Failure.report(:reveal_orphan_scan, org, reason)
        {:error, :orphan_scan_unavailable}
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:reveal_orphan_scan, org, e)
      {:error, :orphan_scan_unavailable}
  end

  @doc false
  # The re-open half. `:reopened` = it opened the approval; `:skipped` = there was nothing to open any more (decided,
  # or an approval appeared since the scan); `:failed` = it could not (already reported by name). A recovery is
  # reported once, and only when one was made.
  @spec reopen_orphan(RevealRequest.t(), String.t(), module(), keyword()) :: :reopened | :skipped | :failed
  def reopen_orphan(req, org, r, opts) do
    case open_engine_approval(req, org, r, Keyword.take(opts, [:approval_resource, :repo])) do
      {:ok, :created} ->
        Samen.Observability.Failure.report_write(:reveal_recover_engine_approval, org, :reopened)
        :reopened

      {:ok, :skipped} ->
        :skipped

      {:error, _reason} ->
        :failed
    end
  end

  @doc """
  The reveal requests this host cannot recover: pending, filed with NO org (`rvq_org_id` NULL: a row from before the
  column that had no engine approval to take its org from, or a request filed without one) and with no plane-global
  engine approval either. No org-scoped queue read can find such a request, so it is SURFACED here (by
  `mix samen.verify.reveal_orgs`) instead of being given a guessed org. Newest first, at most `limit` (default
  #{@orphan_scan_limit}). `{:ok, ids}`, `{:ok, []}` on an unwired host (nothing was opened that could be missing), or
  `{:error, :unavailable}` when the read failed (reported).
  """
  @spec unattributed_requests(keyword()) :: {:ok, [String.t()]} | {:error, :unavailable}
  def unattributed_requests(opts \\ []) do
    r = Keyword.get(opts, :repo, repo())
    limit = Keyword.get(opts, :limit, @orphan_scan_limit)

    requests =
      r.all(
        from(q in RevealRequest,
          where: is_nil(q.org_id) and q.status == "pending",
          order_by: [desc: q.inserted_at, desc: q.id],
          limit: ^limit
        )
      )

    refs = Enum.map(requests, &Samen.Reveal.ApprovalHandler.subject_ref/1)

    case if(refs == [], do: {:ok, MapSet.new()}, else: Samen.Approvals.subject_refs_with_approval(nil, "pii_reveal", refs, opts)) do
      {:ok, opened} ->
        {:ok, for(req <- requests, Samen.Reveal.ApprovalHandler.subject_ref(req) not in opened, do: to_string(req.id))}

      {:error, :no_approvals_module} ->
        {:ok, []}

      {:error, reason} ->
        Samen.Observability.Failure.report(:reveal_orphan_scan, nil, reason)
        {:error, :unavailable}
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:reveal_orphan_scan, nil, e)
      {:error, :unavailable}
  end

  # Join a pending `pii_reveal` approval to its governed RevealRequest (via subject_ref),
  # projecting ONLY token/id/metadata fields — never a vault value.
  defp enrich_pending(approval, r) do
    with {:ok, request_id} <- parse_subject_ref(approval.subject_ref),
         %RevealRequest{} = req <- r.get(RevealRequest, request_id),
         :ok <- still_pending(req, approval) do
      %{
        approval_id: to_string(approval.id),
        request_id: to_string(req.id),
        org_id: approval.org_id,
        subject_id: req.subject_id,
        requestor_id: req.requestor_id,
        reason: req.reason,
        resource: req.resource,
        action: req.action,
        requested_at: approval.requested_at
      }
    else
      # A pending approval that names no request (a garbled subject_ref, or a RevealRequest row that is gone) cannot be
      # approved here, so it is left out of the queue — but an approver must be able to learn that a pending approval
      # went missing from the list, so each one is reported (by name; the ids stay out of the report).
      :error ->
        Samen.Observability.Failure.report(:reveal_pending_enrich, approval.org_id, :unparseable_subject_ref)
        nil

      nil ->
        Samen.Observability.Failure.report(:reveal_pending_enrich, approval.org_id, :request_row_missing)
        nil

      # The request is already decided (approved, denied or cancelled), so this approval can never be decided: the
      # request row is the source of truth for "decided" (ADR-040 §4.7), and an approval a decision can only refuse
      # must not sit in the queue. It is left out and reported by name (it is NOT closed here: a read does not write,
      # and the stray approval is the evidence of how it came to be; `Samen.Approvals.cancel/3` closes it deliberately).
      :request_decided ->
        nil
    end
  end

  defp still_pending(%RevealRequest{status: "pending"}, _approval), do: :ok

  defp still_pending(%RevealRequest{}, approval) do
    Samen.Observability.Failure.report(:reveal_pending_decided, approval.org_id, :request_decided)
    :request_decided
  end

  defp parse_subject_ref("samen:reveal.request:" <> id), do: {:ok, id}
  defp parse_subject_ref(_), do: :error

  @doc """
  DENY a reveal request as a DISTINCT tenant approver (PP-13). Transitions the pending
  `pii_reveal` approval `pending -> rejected` through the EXISTING engine
  (`Samen.Approvals.reject/3` — distinct-party enforced: `denied_by != requestor`), so it
  drops off `pending_for_org/2`, AND records a `denied` event on the TENANT audit chain
  (`write_audit/2` with the tenant `org_id`) so the refusal shows on the tenant's
  `Settings.SecurityLive` "Reveal access" ledger. Grants NOTHING — no `RevealGrant` is ever
  minted on this path; the mask holds by construction.

  Required opts: `:denied_by`. Optional: `:org_id`, `:repo`. Returns `{:ok, %RevealRequest{}}`
  or `{:error, term}` (incl. `{:error, :self_approval}` if the denier is the requestor).
  """
  @spec deny(RevealRequest.t() | binary(), map()) :: {:ok, RevealRequest.t()} | {:error, term}
  def deny(request_or_id, opts \\ %{})

  def deny(%RevealRequest{} = req, opts) do
    r = Map.get(opts, :repo, repo())
    denied_by = fetch!(opts, :denied_by)
    org_id = Map.get(opts, :org_id)

    approval_attrs = %{
      org_id: org_id,
      kind: "pii_reveal",
      subject_ref: Samen.Reveal.ApprovalHandler.subject_ref(req),
      requested_by: req.requestor_id
    }

    # Under the request's row lock, like every decision: a request that is no longer `pending` cannot be denied (it was
    # approved, denied or cancelled already), and no approval is opened for it just to be rejected.
    result =
      reporting_lock_abort(org_id, fn ->
        r.transaction(fn ->
          with :ok <- lock_pending(r, req.id) do
            case reject_through_engine(approval_attrs, denied_by, r, req.id) do
              :ok ->
                record_denial(r, req, denied_by, org_id)
                {:ok, req}

              # nothing was decided: the engine's refusal audit (and an approval it just opened) stay, as before
              {:error, :self_approval} = refused ->
                refused

              {:error, reason} ->
                r.rollback(reason)
            end
          else
            {:error, reason} -> r.rollback(reason)
          end
        end)
      end)

    case result do
      {:ok, outcome} -> outcome
      {:error, _} = err -> err
    end
  end

  def deny(request_id, opts) when is_binary(request_id) do
    r = Map.get(opts, :repo, repo())

    case r.get(RevealRequest, request_id) do
      nil -> {:error, :request_not_found}
      %RevealRequest{} = req -> deny(req, opts)
    end
  end

  # The engine rejects the approval; its handler (`Samen.Reveal.ApprovalHandler.on_reject/2`) marks the request
  # `denied` in the same transaction. An unwired host (no engine) still records the denial and marks the request: a
  # denial that cannot transition an approval must never silently succeed as an unrecorded no-op.
  defp reject_through_engine(approval_attrs, denied_by, r, request_id) do
    with {:ok, approval} <- Samen.Approvals.request(approval_attrs),
         {:ok, _rejected} <- Samen.Approvals.reject(approval.id, denied_by) do
      :ok
    else
      {:error, :no_approvals_module} -> mark_decided(r, request_id, "denied")
      {:error, _} = err -> err
    end
  end

  defp record_denial(r, req, denied_by, org_id) do
    write_audit(r, %{
      event: "denied",
      subject_id: req.subject_id,
      actor_id: denied_by,
      request_id: req.id,
      org_id: org_id,
      detail: "reveal request denied by approver"
    })
  end

  # ==========================================================================
  # 3. Deny-on-read policy (clause (c))
  # ==========================================================================

  @doc """
  Is there an ACTIVE, unexpired, distinct-party grant that authorizes THIS actor
  (as the **requestor**) to reveal `subject_id`?

  ## Who holds the reveal capability (Gate-0 vault-stack fix, P1 authz)

  The capability binds to the **REQUESTOR**, gated on a **distinct approver** —
  NOT to the approver. `active?/2` returns `true` only when there is a grant whose
  `requestor_id == actor` AND whose `granted_by != requestor_id` (a distinct party
  approved it). The approver enables; the requestor reveals.

  This closes the self-serve-via-throwaway-requestor collusion the earlier
  approver-is-revealer model left open: an operator could file a throwaway
  `RevealRequest` (as a burner `requestor_id`) and then approve it themselves,
  ending up holding the reveal capability as the approver. Under the requestor-
  bound model, the operator would have to BE the requestor to reveal — and then a
  DISTINCT second party must approve, so a single actor can never both request and
  authorize their own reveal.

  This is the deny-on-read policy (clause (c)): it DENIES the moment
  `now() > expires_at`, computed against the row's `expires_at`, with NO dependence
  on the auto-revoke job having run. A revoked grant (revoked_at set) also denies.

  Returns `true` only for a live grant authorizing `actor` as the distinct-party-
  approved requestor. Everything else → `false` (fail closed).
  """
  @spec active?(term(), String.t(), keyword()) :: boolean()
  def active?(actor, subject_id, opts \\ []) do
    r = Keyword.get(opts, :repo, repo())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    requestor_id = actor_id(actor)

    query =
      from(g in RevealGrant,
        where:
          g.subject_id == ^subject_id and
            # Capability binds to the REQUESTOR, not the approver (P1 authz fix).
            g.requestor_id == ^requestor_id and
            # DISTINCT-PARTY invariant re-checked on read: never honor a grant
            # whose approver equals its requestor (defence in depth over the DB
            # CHECK — a row can never have this, but we refuse it on read too, so
            # a self-approved grant can never authorize a reveal).
            g.granted_by != g.requestor_id and
            is_nil(g.revoked_at) and
            g.expires_at > ^now,
        select: g.id,
        limit: 1
      )

    r.exists?(query)
  end

  @doc """
  List the ACTIVE reveal windows this actor currently holds AS THE REQUESTOR — the
  legibility data for the R-P6 reveal-window UI (who approved, when it expires).

  This is a READ-ONLY accountability projection: it applies the SAME gate as
  `active?/3` (requestor-bound, distinct-party, unrevoked, `expires_at > now`) and returns
  the grant facts `%{subject_id, granted_by, expires_at}` instead of a boolean. It does
  NOT change enforcement — `active?/3` remains the authorization chokepoint; this only
  surfaces the already-recorded grant so a human can SEE that a privileged window is open,
  by whom, and until when.

  Note the honest scope: a reveal grant is SUBJECT-WIDE (keyed on `subject_id` +
  `requestor_id`, no field filter), so an open window authorizes resolving the whole
  subject record, not a single field — the UI copy must say so.
  """
  @spec active_windows(term(), keyword()) :: [
          %{subject_id: String.t(), granted_by: String.t(), expires_at: DateTime.t()}
        ]
  def active_windows(actor, opts \\ []) do
    r = Keyword.get(opts, :repo, repo())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    requestor_id = actor_id(actor)

    r.all(
      from(g in RevealGrant,
        where:
          g.requestor_id == ^requestor_id and
            g.granted_by != g.requestor_id and
            is_nil(g.revoked_at) and
            g.expires_at > ^now,
        select: %{
          subject_id: g.subject_id,
          granted_by: g.granted_by,
          expires_at: g.expires_at
        }
      )
    )
  end

  # ==========================================================================
  # 4. Revoke (manual) — sets revoked_at only, never expires_at
  # ==========================================================================

  @doc """
  Manually revoke a grant now. Sets `revoked_at` (NOT `expires_at` — clause (e)). Idempotent: an already-revoked grant
  returns `{:ok, grant}` and writes nothing more.

  The revoke commits in a transaction that does not touch the audit chain: the grant is locked, `revoked_at` is set and
  the `revoked` row of the reveal audit table is written, together. Its event is then written to the audit chain of the
  grant's OWN organisation (the org of the request the grant was approved from, `rvq_org_id`, so it rides the same
  tenant chain and `Settings.SecurityLive` ledger as the request and the grant), in a transaction of its own, exactly
  once, at once when the chain is available. An event the chain could not take then is chained by
  `Samen.Reveal.ExpirySweepWorker` (every 15 minutes). A grant whose request has no org chains under the reserved
  `__global__` operator chain.

  `opts[:org_id]`, when given, must name the grant's org: any other answers `{:error, :not_found}`, the same answer as
  an unknown grant, and nothing is written. A caller that is itself inside a transaction owns the commit: the chain
  event is then left to the sweep.
  When the grant's row is locked by another transaction and a lock timeout is set, the answer is
  `{:error, :unavailable}`.
  """
  @spec revoke(binary(), map()) :: {:ok, RevealGrant.t()} | {:error, term}
  def revoke(grant_id, opts \\ %{}) do
    actor = Map.get(opts, :actor_id, "system:manual_revoke")
    revoke_and_audit(grant_id, opts, "revoked", actor, fn _grant -> "manual revoke" end)
  end

  @doc false
  # The expiry path (`Samen.Reveal.AutoRevokeWorker`, `Samen.Reveal.ExpirySweepWorker`): the SAME mechanism as
  # `revoke/2`, writing `expired`.
  @spec auto_revoke(binary(), map()) :: {:ok, RevealGrant.t()} | {:error, term}
  def auto_revoke(grant_id, opts \\ %{}) do
    revoke_and_audit(grant_id, opts, "expired", "system:auto_revoke", fn grant ->
      "auto-revoked at expires_at=#{DateTime.to_iso8601(grant.expires_at)}"
    end)
  end

  defp revoke_and_audit(grant_id, opts, event, actor, detail_fun) do
    r = Map.get(opts, :repo, repo())
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    nested? = r.in_transaction?()

    # Step 1: the revoke and its audit-table row, in one transaction that never touches the audit chain.
    result =
      reporting_lock_abort(Map.get(opts, :org_id), fn ->
        r.transaction(fn ->
          # the grant row is locked, so two concurrent revokes write one record, not two
          locked = r.one(from(g in RevealGrant, where: g.id == ^grant_id, lock: "FOR UPDATE"))

          with %RevealGrant{} = grant <- locked || {:error, :not_found},
               {:ok, _org_id} <- grant_org(r, grant, Map.get(opts, :org_id)) do
            revoke_locked(r, grant, now, event, actor, detail_fun)
          else
            {:error, reason} -> r.rollback(reason)
          end
        end)
      end)

    case result do
      {:ok, grant} ->
        # Step 2: the chain event, after the revoke committed, in its own transaction. A caller's own transaction owns
        # the commit, so there it is left to the sweep.
        if chain_now?(Map.get(opts, :chain), nested?), do: _ = chain_lifecycle_event(grant.id, %{repo: r})
        {:ok, grant}

      {:error, _} = err ->
        err
    end
  end

  # `chain: :later` is a test seam: step 1 only, the state a crash between the two steps leaves behind.
  defp chain_now?(:later, _nested?), do: false
  defp chain_now?(_auto, nested?), do: not nested?

  defp revoke_locked(_r, %RevealGrant{revoked_at: %DateTime{}} = grant, _now, _event, _actor, _detail), do: grant

  defp revoke_locked(r, %RevealGrant{} = grant, now, event, actor, detail_fun) do
    with {:ok, revoked} <- grant |> Ecto.Changeset.change(revoked_at: now, updated_at: now) |> r.update(),
         {:ok, _row} <-
           r.insert(
             audit_changeset(%{
               event: event,
               subject_id: grant.subject_id,
               actor_id: actor,
               request_id: grant.request_id,
               grant_id: grant.id,
               detail: detail_fun.(grant)
             })
           ) do
      revoked
    else
      {:error, reason} -> r.rollback(reason)
    end
  end

  @doc """
  Write a revoked grant's lifecycle event (`revoked` / `expired`) to its organisation's audit chain, exactly once.

  In ONE transaction: the grant row is locked, its `revoked`/`expired` audit-table row is read, and, when the grant's
  chain (the request's org, or `__global__`) holds no `grant_lifecycle` entry for this grant and event, the entry is
  appended. A second call, a concurrent one or a sweep run finds it there and writes nothing (`:already`). Any error
  or raise is reported by name and answered `{:error, _}`: the revoke it records stands either way.

  Returns `:ok`, `:already`, `:not_revoked` or `{:error, reason}`.
  """
  @spec chain_lifecycle_event(binary(), map()) :: :ok | :already | :not_revoked | {:error, term}
  def chain_lifecycle_event(grant_id, opts \\ %{}) do
    r = Map.get(opts, :repo, repo())

    result =
      r.transaction(fn ->
        with %RevealGrant{revoked_at: %DateTime{}} = grant <-
               r.one(from(g in RevealGrant, where: g.id == ^grant_id, lock: "FOR UPDATE")) || :not_revoked,
             %RevealAudit{} = row <- revocation_row(r, grant) || reconcile_missing_row(r, grant) do
          org = request_org_of(r, grant) || Samen.AuditChain.global_org()

          if chained?(r, org, grant, row.event) do
            :already
          else
            chain_write(r, org, grant, row)
          end
        else
          %RevealGrant{} -> :not_revoked
          :not_revoked -> :not_revoked
        end
      end)

    case result do
      {:ok, outcome} when outcome in [:ok, :already, :not_revoked] ->
        outcome

      {:error, reason} ->
        Samen.Observability.Failure.report_write(:reveal_chain_event, nil, reason)
        {:error, reason}
    end
  rescue
    e ->
      Samen.Observability.Failure.report_write(:reveal_chain_event, nil, e)
      {:error, :unavailable}
  end

  # A revoked grant with no `revoked`/`expired` audit row (data from before the row was written with the revoke): the
  # row is written now, in the chaining transaction, from the grant's own `revoked_at`, marked as reconciled, and the
  # repair is reported by name. The chain then records it like any other revoke.
  defp reconcile_missing_row(r, %RevealGrant{} = grant) do
    Samen.Observability.Failure.report_write(:reveal_audit_row_reconciled, nil, :no_audit_row)

    case r.insert(
           audit_changeset(%{
             event: "revoked",
             subject_id: grant.subject_id,
             actor_id: "system:reconcile",
             request_id: grant.request_id,
             grant_id: grant.id,
             detail: "reconciled: the revoke at #{DateTime.to_iso8601(grant.revoked_at)} had no audit row",
             recorded_at: grant.revoked_at
           })
         ) do
      {:ok, row} -> row
      {:error, reason} -> r.rollback(reason)
    end
  end

  @doc false
  # The one place the chain detail's event prefix (`event=<e> `) is built: the chain write, the exactly-once check and
  # the sweep's anti-join all read it from here.
  def lifecycle_prefix(event), do: "event=#{event} "

  @doc false
  # The revoke events a grant's lifecycle can end with, as a POSIX regex over the chain detail (the sweep's anti-join).
  def lifecycle_regex do
    "^(" <> Enum.map_join(["revoked", "expired"], "|", &Regex.escape(lifecycle_prefix(&1))) <> ")"
  end

  defp chain_write(r, org, grant, %RevealAudit{} = row) do
    case Samen.AuditChain.Writer.write(r, %{
           org_id: org,
           event_type: "grant_lifecycle",
           subject_id: grant.subject_id,
           actor_id: row.actor_id,
           correlation_id: grant.id,
           detail: lifecycle_prefix(row.event) <> String.trim(row.detail || ""),
           occurred_at: row.recorded_at
         }) do
      {:ok, _} -> :ok
      {:error, reason} -> r.rollback(reason)
    end
  end

  defp revocation_row(r, %RevealGrant{id: id}) do
    r.one(
      from(a in RevealAudit,
        where: a.grant_id == ^id and a.event in ["revoked", "expired"],
        order_by: [asc: a.recorded_at],
        limit: 1
      )
    )
  end

  defp chained?(r, org, %RevealGrant{id: id}, event) do
    r.exists?(
      from(e in Samen.AuditChain.Entry,
        where:
          e.org_id == ^org and e.event_type == "grant_lifecycle" and e.correlation_id == ^id and
            like(e.detail, ^(lifecycle_prefix(event) <> "%"))
      )
    )
  end

  # The org a grant belongs to, as the chain files it: its request's stored `rvq_org_id`, or nil.
  defp request_org_of(r, %RevealGrant{request_id: request_id}) do
    RowSecurity.across("the request says which organization a grant is of", fn ->
      case r.get(RevealRequest, request_id) do
        %RevealRequest{org_id: org} ->
          org

        nil ->
          Samen.Observability.Failure.report_write(:reveal_chain_event_org, nil, :request_not_found)
          nil
      end
    end)
  end

  # The org a grant belongs to: its request's `rvq_org_id`, never the caller's word. A caller that names an org must
  # name that one, else the answer is `:not_found` (the same as an unknown grant). Removing access is never refused
  # for want of an org: a request that is gone, or that was filed with no org, still revokes, chained under the
  # `__global__` operator chain, and says so (reported by name).
  defp grant_org(r, %RevealGrant{request_id: request_id}, named) do
    RowSecurity.across("the request says which organization a grant is of", fn ->
      own =
        case r.get(RevealRequest, request_id) do
          %RevealRequest{org_id: org} when is_binary(org) ->
            org

          %RevealRequest{} ->
            Samen.Observability.Failure.report_write(:reveal_revoke_org, nil, :request_without_org)
            nil

          nil ->
            Samen.Observability.Failure.report_write(:reveal_revoke_org, nil, :request_not_found)
            nil
        end

      cond do
        is_nil(named) -> {:ok, own}
        own != nil and Ecto.UUID.cast(named) == {:ok, own} -> {:ok, own}
        true -> {:error, :not_found}
      end
    end)
  end

  # ==========================================================================
  # 5. No renew-in-place (clause (e)) — the red-path handle
  # ==========================================================================

  @doc """
  Attempt to extend a grant's `expires_at`. This ALWAYS fails with
  `{:error, :no_renew_in_place}` — the grant model ships no renew path (clause
  (e)). This function exists ONLY so the red-path test can prove that extending a
  window is refused; there is no code path anywhere that mutates `expires_at`.

  Re-access requires a fresh `request/1` + `approve/2`.
  """
  @spec attempt_extend(binary(), DateTime.t()) :: {:error, :no_renew_in_place}
  def attempt_extend(_grant_id, _new_expires_at) do
    {:error, :no_renew_in_place}
  end

  # ==========================================================================
  # Samen.Reveal.Grant behaviour — operator-class actor gate
  # ==========================================================================

  @impl Samen.Reveal.Grant
  def granted?(%Context{actor: actor, subject_id: subject_id}) when is_binary(subject_id) do
    # T4.4 clause (d): a SUSPENDED operator (breadth-budget breach) is denied on
    # EVERY reveal path, including the routine grant path — even a live grant does
    # not authorize a suspended operator. suspended?/2 fails closed (treats an
    # unreachable suspension table as suspended), so an ambient DB failure cannot
    # silently disable the gate.
    not Samen.OperatorPlane.Suspension.suspended?(actor) and active?(actor, subject_id)
  end

  # No subject scope in the context ⇒ cannot resolve a grant ⇒ deny (fail closed).
  def granted?(%Context{}), do: false

  @doc """
  The batch form of `granted?/1` (ADR-052 §2.4.1): for each context, in order, exactly the
  verdict `granted?/1` gives — per actor, ONE suspension check (a suspended operator is denied
  on every context; the check fails closed) and ONE grant read over all the subjects
  (`active_subjects/3`, the same requestor-bound, distinct-party, unrevoked, unexpired gate as
  `active?/3`). A context with no binary subject is denied. Nothing is cached: a second call
  reads again (deny-on-read).
  """
  @impl Samen.Reveal.Grant
  @spec granted_many([Context.t()]) :: [boolean()]
  def granted_many(contexts) when is_list(contexts) do
    live =
      contexts
      |> Enum.group_by(& &1.actor, & &1.subject_id)
      |> Map.new(fn {actor, subjects} ->
        subjects = subjects |> Enum.filter(&is_binary/1) |> Enum.uniq()

        allowed =
          if subjects == [] or Samen.OperatorPlane.Suspension.suspended?(actor),
            do: MapSet.new(),
            else: active_subjects(actor, subjects)

        {actor, allowed}
      end)

    Enum.map(contexts, fn
      %Context{actor: actor, subject_id: sid} when is_binary(sid) ->
        MapSet.member?(Map.fetch!(live, actor), sid)

      %Context{} ->
        false
    end)
  end

  @doc """
  The subset of `subject_ids` on which `actor` holds a LIVE grant as the requestor — the gate
  of `active?/3` (requestor-bound, distinct-party, unrevoked, `expires_at > now`) over many
  subjects in ONE query.
  """
  @spec active_subjects(term(), [String.t()], keyword()) :: MapSet.t(String.t())
  def active_subjects(actor, subject_ids, opts \\ []) do
    r = Keyword.get(opts, :repo, repo())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    requestor_id = actor_id(actor)

    query =
      from(g in RevealGrant,
        where:
          g.subject_id in ^subject_ids and
            g.requestor_id == ^requestor_id and
            g.granted_by != g.requestor_id and
            is_nil(g.revoked_at) and
            g.expires_at > ^now,
        select: g.subject_id,
        distinct: true
      )

    query |> r.all() |> MapSet.new()
  end

  # ==========================================================================
  # Audit (clause (f)) — plain rows now; hash chain is Phase 4 (G4)
  # ==========================================================================

  @doc """
  Write a reveal-grant lifecycle audit row AND a corresponding `aud_event` row
  (T2.2 migration: grant lifecycle events write to the append-only event tier
  carrying tokens only).

  Both writes share the caller's transaction context where `r` is already in a
  transaction; the `aud_event` insert is a second INSERT in the same connection.
  If the `aud_event` or `aud_chain` table does not exist the chain write returns an
  error (`Samen.AuditChain.Writer` writes nothing and reports it): `strict: true` callers
  get it back and roll back, the others keep the `rvl_reveal_audit` row, which always lands,
  and the failure is reported by name.

  The `aud_event` row carries ONLY opaque/token-safe fields:
    * `event_type` — "grant_lifecycle"
    * `subject_id` — the subject's UUID / token (NOT plaintext PII)
    * `actor_id`   — the operator actor id (NOT plaintext name)
    * `correlation_id` — the request or grant UUID
    * `detail`     — operator-authored lifecycle metadata (event name, outcome token)
  """
  @spec write_audit(module(), map(), keyword()) :: {:ok, RevealAudit.t()} | {:error, term}
  def write_audit(r, attrs, opts \\ []) do
    # Atom keys ONLY, refused loudly. Ecto's `cast/4` inspects only the first key its map iterator yields,
    # so a large string-keyed map can slip past it; the chain fields below read atom keys, so such a map
    # would be written with a nil correlation id. Every in-repo caller passes an atom-keyed literal.
    unless Enum.all?(Map.keys(attrs), &is_atom/1) do
      raise ArgumentError, "Grants.write_audit/3 requires atom keys; got #{inspect(Map.keys(attrs))}"
    end

    result = r.insert(audit_changeset(attrs))

    # Also emit to the aud_event tier AND the T4.3 hash chain (grant lifecycle events
    # are mirrored to the append-only event/audit tier carrying tokens only, and sealed
    # into the tamper-evident, tenant-readable chain the operator cannot edit — ADR-002).
    # The T2.2/T4.3 migrations (the kernel schema's V01 for `aud_chain`) ensure the tables exist before this code runs;
    # a missing `aud_chain` is an `{:error, :audit_chain_unavailable}` from the writer (nothing written), handled below.
    chain =
      Samen.AuditChain.Writer.write(r, %{
      # Reveal/grant events ride the subject's org chain when the caller supplies an
      # org_id; otherwise the reserved "__global__" operator chain (ADR-002 §2.1).
      org_id: attrs[:org_id] || Samen.AuditChain.global_org(),
      event_type: "grant_lifecycle",
      subject_id: attrs[:subject_id],
      actor_id: attrs[:actor_id],
      correlation_id: attrs[:grant_id] || attrs[:request_id],
      detail:
        lifecycle_prefix(attrs[:event]) <> "#{(attrs[:detail] || "") |> String.trim()}",
      occurred_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
      })

    # A chain write that failed is never silent. Callers that GRANT or open access pass `strict: true` and get
    # the error back (their transaction rolls back); the revoke and expiry path does not use it (its chain
    # event is written by `chain_lifecycle_event/2`). Denial and the erasure record keep the primary result.
    case chain do
      {:ok, _} ->
        result

      {:error, reason} ->
        Samen.Observability.Failure.report_write(:reveal_audit_chain, attrs[:org_id], reason)
        if Keyword.get(opts, :strict, false), do: {:error, reason}, else: result
    end
  end

  @doc "List audit rows for a subject, newest first (for tests / operator UI)."
  @spec audit_for(String.t(), keyword()) :: [RevealAudit.t()]
  def audit_for(subject_id, opts \\ []) do
    r = Keyword.get(opts, :repo, repo())

    r.all(
      from(a in RevealAudit,
        where: a.subject_id == ^subject_id,
        order_by: [desc: a.recorded_at]
      )
    )
  end

  # ==========================================================================
  # Internal
  # ==========================================================================

  defp grant_changeset(attrs) do
    %RevealGrant{}
    |> Ecto.Changeset.cast(attrs, [
      :id,
      :request_id,
      :subject_id,
      :requestor_id,
      :granted_by,
      :reason,
      :resource,
      :action,
      :expires_at,
      :inserted_at,
      :updated_at
    ])
    |> Ecto.Changeset.validate_required([
      :request_id,
      :subject_id,
      :requestor_id,
      :granted_by,
      :reason,
      :expires_at
    ])
    # Surface the DB CHECK as a changeset error rather than a raw exception when
    # possible; the constraint name matches the migration.
    |> Ecto.Changeset.check_constraint(:granted_by,
      name: :rvg_distinct_party,
      message: "granted_by must differ from requestor_id (distinct-party approval)"
    )
  end

  defp audit_changeset(attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    %RevealAudit{}
    |> Ecto.Changeset.cast(Map.put_new(attrs, :recorded_at, now), [
      :event,
      :subject_id,
      :actor_id,
      :request_id,
      :grant_id,
      :detail,
      :recorded_at
    ])
    |> Ecto.Changeset.validate_required([:event, :subject_id])
  end

  defp actor_id(actor) when is_binary(actor), do: actor
  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(actor), do: to_string(actor)

  defp fetch!(map, key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> raise ArgumentError, "missing required key #{inspect(key)}"
    end
  end
end
