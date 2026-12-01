defmodule Samen.Reveal.RevokeRaiseTest do
  @moduledoc """
  The revoke commits before the chain step starts, so a chain write that RAISES (an advisory-lock timeout, a dropped
  connection, a deadlock inside the append) cannot undo it. Proven on COMMITTED rows (`Samen.TestSandbox.auto!/1`:
  inside the shared sandbox a raise rolls back the sandbox's own transaction, grant and all, which a real transaction
  never does to one that already committed).

  The fault raises before any chain row is written, so nothing is left committed in the chain; the request, grant and
  reveal audit rows the test commits are deleted on exit.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Samen.FaultRepo
  alias Samen.Reveal.{Grants, RevealAudit, RevealGrant, RevealRequest}

  @repo SamenCore.TestRepo

  setup do
    Samen.TestSandbox.auto!(@repo)
    FaultRepo.heal()
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    org = Ecto.UUID.generate()

    req =
      @repo.insert!(%RevealRequest{
        subject_id: "raise-subject-#{System.unique_integer([:positive])}",
        requestor_id: "raise-requestor",
        reason: "ticket 502: raise proof",
        status: "approved",
        org_id: org,
        inserted_at: now,
        updated_at: now
      })

    grant =
      @repo.insert!(%RevealGrant{
        request_id: req.id,
        subject_id: req.subject_id,
        requestor_id: req.requestor_id,
        granted_by: "raise-approver",
        reason: req.reason,
        expires_at: DateTime.add(now, 3600, :second),
        inserted_at: now,
        updated_at: now
      })

    on_exit(fn ->
      FaultRepo.heal()
      @repo.delete_all(from(a in RevealAudit, where: a.grant_id == ^grant.id))
      @repo.delete_all(from(g in RevealGrant, where: g.id == ^grant.id))
      @repo.delete_all(from(q in RevealRequest, where: q.id == ^req.id))
    end)

    {:ok, grant: grant}
  end

  test "a chain write that raises: the revoke is committed, answered {:ok, _}, and the raise is reported", %{grant: grant} do
    FaultRepo.fail([{:sql, "pg_advisory_xact_lock"}])

    log =
      capture_log(fn ->
        assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id, %{repo: FaultRepo})
      end)

    FaultRepo.heal()
    assert log =~ "write=reveal_chain_event"
    assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
    assert [%RevealAudit{event: "revoked"}] = @repo.all(from(a in RevealAudit, where: a.grant_id == ^grant.id))

    # the raise happened before any chain row: nothing for this grant is in the chain
    refute @repo.exists?(from(e in Samen.AuditChain.Entry, where: e.correlation_id == ^grant.id))
  end
end
