defmodule Samen.Reveal.RevokeLockTest do
  @moduledoc """
  A revoke takes the grant's row lock (`SELECT … FOR UPDATE`), so two revokes of one grant write one event. Proven with
  TWO real connections (the shared sandbox is one connection, so this module runs the pool in `:auto`).

  A holder transaction takes a `FOR KEY SHARE` lock on a committed grant row and keeps it (it does not conflict with the
  revoke's plain UPDATE of a non-key column, so only the revoke's own `FOR UPDATE` read can be made to wait by it); a
  second connection, with a short
  `lock_timeout`, tries to revoke it. Without the lock the second connection never waits: it revokes at once. WITH the
  lock it waits and Postgres aborts it (`lock_not_available`), which the kernel answers `{:error, :unavailable}`
  (reported, never retried, never raised) and leaves the grant unrevoked.

  Only the request and grant rows are committed, deleted on exit; every revoke the second connection attempts runs
  inside a transaction it rolls back (a committed audit row would break the append-only `Samen.AuditChainTest`).
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Samen.Reveal.{Grants, RevealAudit, RevealGrant, RevealRequest}

  @repo SamenCore.TestRepo

  setup do
    # the tasks below work on rows of an organization, as the page that starts one would have named (ADR-066)
    Samen.RowSecurity.put_across("a test")
    Samen.TestSandbox.auto!(@repo)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    org = Ecto.UUID.generate()

    req =
      @repo.insert!(%RevealRequest{
        subject_id: "revlock-subject-#{System.unique_integer([:positive])}",
        requestor_id: "revlock-requestor",
        reason: "ticket 501: revoke lock proof",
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
        granted_by: "revlock-approver",
        reason: req.reason,
        expires_at: DateTime.add(now, 3600, :second),
        inserted_at: now,
        updated_at: now
      })

    on_exit(fn ->
      @repo.delete_all(from(a in RevealAudit, where: a.grant_id == ^grant.id))
      @repo.delete_all(from(g in RevealGrant, where: g.id == ^grant.id))
      @repo.delete_all(from(q in RevealRequest, where: q.id == ^req.id))
    end)

    {:ok, grant: grant, org: org}
  end

  defp hold_lock(grant) do
    parent = self()

    task =
      Task.async(fn ->
        @repo.transaction(fn ->
          @repo.all(from(g in RevealGrant, where: g.id == ^grant.id, lock: "FOR KEY SHARE"))
          send(parent, :locked)

          receive do
            :release -> :ok
          after
            10_000 -> :timed_out
          end

          @repo.rollback(:held)
        end)
      end)

    assert_receive :locked, 5_000
    task
  end

  defp release(task) do
    send(task.pid, :release)
    assert {:error, :held} = Task.await(task)
  end

  # `fun` on a SECOND connection, inside a transaction that is always rolled back, with a short lock_timeout.
  defp contend(fun) do
    Task.async(fn ->
      {:error, result} =
        @repo.transaction(fn ->
          @repo.query!("SET LOCAL lock_timeout = '150ms'")
          @repo.rollback(fun.())
        end)

      result
    end)
    |> Task.await()
  end

  test "CONTROL: with no holder the revoke is not made to wait: it revokes at once", %{grant: grant, org: org} do
    assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = contend(fn -> Grants.revoke(grant.id, %{org_id: org}) end)
  end

  test "a revoke WAITS for a grant another connection holds and is reported unavailable; the grant stays live",
       %{grant: grant, org: org} do
    holder = hold_lock(grant)

    log =
      capture_log(fn ->
        assert {:error, :unavailable} = contend(fn -> Grants.revoke(grant.id, %{org_id: org}) end)
        assert {:error, :unavailable} = contend(fn -> Grants.auto_revoke(grant.id) end)
      end)

    assert log =~ "write=reveal_decision_lock"
    assert log =~ "cause=lock_not_available"

    release(holder)
    assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, grant.id)
  end

  describe "the chain step (chain_lifecycle_event/2) takes the same row lock" do
    setup %{grant: grant} do
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      @repo.update_all(from(g in RevealGrant, where: g.id == ^grant.id), set: [revoked_at: now])

      @repo.insert!(%RevealAudit{
        event: "revoked",
        subject_id: grant.subject_id,
        actor_id: "revlock-operator",
        request_id: grant.request_id,
        grant_id: grant.id,
        detail: "manual revoke",
        recorded_at: now
      })

      :ok
    end

    test "CONTROL: with no holder the chain step is not made to wait: it chains", %{grant: grant} do
      assert :ok = contend(fn -> Grants.chain_lifecycle_event(grant.id, %{repo: @repo}) end)
    end

    test "with a holder it WAITS, is answered unavailable and reported, and writes nothing", %{grant: grant} do
      holder = hold_lock(grant)

      log =
        capture_log(fn ->
          assert {:error, :unavailable} = contend(fn -> Grants.chain_lifecycle_event(grant.id, %{repo: @repo}) end)
        end)

      assert log =~ "write=reveal_chain_event"
      release(holder)
      refute @repo.exists?(from(e in Samen.AuditChain.Entry, where: e.correlation_id == ^grant.id))
    end
  end
end
