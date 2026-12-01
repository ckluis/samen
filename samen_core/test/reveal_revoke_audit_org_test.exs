defmodule Samen.RevealRevokeAuditOrgTest do
  @moduledoc """
  A revoked (or expired) reveal grant is recorded in the audit chain of ITS OWN organisation. The revoke commits in a
  transaction that never touches the chain (the grant update and its audit-table row); the chain event is then written
  in a transaction of its own, exactly once, and the sweep chains any revoked grant whose event is missing.

  `chain: :later` runs step 1 only, which is the state a crash between the two steps leaves behind. Outside a
  transaction of the caller's own (the shared sandbox does not count as one) a revoke chains its event itself.

  Every refusal is paired with a positive control through the same call.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Samen.{AuditChain, FaultRepo}
  alias Samen.Reveal.{Grants, RevealGrant, RevealRequest}

  @repo SamenCore.TestRepo

  setup do
    Samen.TestSandbox.shared!(@repo)
    FaultRepo.heal()
    on_exit(&FaultRepo.heal/0)
    :ok
  end

  defp uniq(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp granted(org_id) do
    subject = uniq("sub-rev")
    attrs = %{subject_id: subject, requestor_id: uniq("req"), reason: "support case"}
    attrs = if org_id, do: Map.put(attrs, :org_id, org_id), else: attrs
    {:ok, req} = Grants.request(attrs)
    {:ok, grant} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: org_id})
    {subject, grant}
  end

  # the chain rows themselves (the tenant ledger refuses the reserved `__global__` partition, so it cannot show it)
  defp lifecycle(org, subject, event) do
    @repo.all(
      from(e in AuditChain.Entry,
        where: e.org_id == ^org and e.event_type == "grant_lifecycle" and e.subject_id == ^subject,
        select: e.detail
      )
    )
    |> Enum.filter(&(&1 =~ "event=#{event}"))
  end

  defp ledger(org, subject, event),
    do: Enum.filter(AuditChain.reveal_events_for_org(org), &(&1.subject_id == subject and &1.detail =~ "event=#{event}"))

  defp chain_count(org) do
    {:ok, %{entries: n}} = AuditChain.verify_chain(org)
    n
  end

  describe "the event lands in the grant's own org chain" do
    test "revoked is in the org's chain and ledger, not in __global__" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)
      global_before = lifecycle(AuditChain.global_org(), subject, "revoked")
      assert global_before == []

      # the caller does not even name the org: it comes from the grant's own request
      assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id)

      assert [_] = lifecycle(org, subject, "revoked")
      assert [_] = ledger(org, subject, "revoked")
      assert lifecycle(AuditChain.global_org(), subject, "revoked") == []
    end

    test "the org's chain still verifies after request -> approve -> revoke, and grew by the revoke" do
      org = Ecto.UUID.generate()
      {_subject, grant} = granted(org)
      before = chain_count(org)

      assert {:ok, _} = Grants.revoke(grant.id, %{org_id: org})

      assert chain_count(org) == before + 1
      assert {:ok, %{entries: _}} = AuditChain.verify_chain(org)
    end

    test "a grant whose request has no org chains under __global__ (positive control)" do
      {subject, grant} = granted(nil)
      assert {:ok, _} = Grants.revoke(grant.id)
      assert [_] = lifecycle(AuditChain.global_org(), subject, "revoked")
    end
  end

  describe "a mismatched caller org is answered :not_found" do
    test "another org: not found, nothing written, grant still live; its own org (control) revokes" do
      org = Ecto.UUID.generate()
      other = Ecto.UUID.generate()
      {subject, grant} = granted(org)
      mine = chain_count(org)
      theirs = chain_count(other)
      globals = chain_count(AuditChain.global_org())

      assert {:error, :not_found} = Grants.revoke(grant.id, %{org_id: other})
      # the same answer an unknown grant gets
      assert {:error, :not_found} = Grants.revoke(Ecto.UUID.generate(), %{org_id: other})

      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, grant.id)
      assert {chain_count(org), chain_count(other), chain_count(AuditChain.global_org())} == {mine, theirs, globals}
      assert lifecycle(org, subject, "revoked") == []

      assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id, %{org_id: org})
    end

    test "naming an org for a grant that has none is not found" do
      {_subject, grant} = granted(nil)
      assert {:error, :not_found} = Grants.revoke(grant.id, %{org_id: Ecto.UUID.generate()})
      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, grant.id)
    end
  end

  describe "the revoke commits without the chain; the sweep chains it" do
    test "chain write RETURNS an error: the revoke stands, and the sweep chains the event once the chain is back" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      FaultRepo.fail([:probe])

      capture_log(fn ->
        assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id, %{repo: FaultRepo})
      end)

      FaultRepo.heal()

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
      assert [_] = Grants.audit_for(subject) |> Enum.filter(&(&1.event == "revoked"))
      assert lifecycle(org, subject, "revoked") == []

      assert %{failed: 0} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo)

      assert [_] = lifecycle(org, subject, "revoked")
      assert [_] = ledger(org, subject, "revoked")
      assert lifecycle(AuditChain.global_org(), subject, "revoked") == []
      assert {:ok, %{entries: _}} = AuditChain.verify_chain(org)
    end

    test "crash window: step 1 committed and the chain step never ran -> the sweep chains it" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      # step 1 only: the process "died" before the chain step
      assert {:ok, _} = Grants.revoke(grant.id, %{chain: :later})
      assert lifecycle(org, subject, "revoked") == []

      assert %{failed: 0} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo)
      assert [_] = lifecycle(org, subject, "revoked")
    end

    test "the auto-revoke worker expires the grant; its event is in the org's chain, once" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      assert :ok = Samen.Reveal.AutoRevokeWorker.perform(%Oban.Job{args: %{"grant_id" => grant.id}})

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
      assert [_] = lifecycle(org, subject, "expired")
      assert %{failed: 0} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo)
      assert [_] = lifecycle(org, subject, "expired")
      assert lifecycle(AuditChain.global_org(), subject, "expired") == []
    end
  end

  describe "exactly once" do
    test "a second chain attempt and a sweep run write nothing" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)
      {:ok, _} = Grants.revoke(grant.id, %{chain: :later})

      assert :ok = Grants.chain_lifecycle_event(grant.id)
      count = chain_count(org)

      assert :already = Grants.chain_lifecycle_event(grant.id)
      assert %{failed: 0} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo)
      assert chain_count(org) == count
      assert [_] = lifecycle(org, subject, "revoked")
    end

    test "a second attempt from another process (serialised on the one sandbox connection) writes nothing" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)
      {:ok, _} = Grants.revoke(grant.id, %{chain: :later})
      parent = self()

      tasks =
        for _ <- 1..2 do
          Task.async(fn ->
            Ecto.Adapters.SQL.Sandbox.allow(@repo, parent, self())
            Grants.chain_lifecycle_event(grant.id)
          end)
        end

      outcomes = tasks |> Task.await_many() |> Enum.sort()
      assert outcomes == [:already, :ok]
      assert [_] = lifecycle(org, subject, "revoked")
    end

    test "an unrevoked grant has nothing to chain (control)" do
      {_subject, grant} = granted(Ecto.UUID.generate())
      assert :not_revoked = Grants.chain_lifecycle_event(grant.id)
    end
  end

  describe "a grant whose request is gone or has no org is still revoked" do
    test "request row gone: revoked, chained under __global__, reported by name" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)
      # a legacy grant whose request row no longer exists (`rvg_request_id` carries no foreign key)
      @repo.query!("DELETE FROM rvq_reveal_request WHERE rvq_id = $1", [Ecto.UUID.dump!(grant.request_id)])

      log = capture_log(fn -> assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id) end)

      assert [_] = lifecycle(AuditChain.global_org(), subject, "revoked")
      assert log =~ "reveal_revoke_org"
    end

    test "request with no org: revoked, chained under __global__, reported by name" do
      {subject, grant} = granted(nil)
      log = capture_log(fn -> assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id) end)
      assert [_] = lifecycle(AuditChain.global_org(), subject, "revoked")
      assert log =~ "reveal_revoke_org"
    end
  end

  describe "the three events of a grant share one chain (org canonicalised once)" do
    test "an upper-case UUID at request and approve: requested, granted and revoked are in the one canonical chain" do
      canonical = Ecto.UUID.generate()
      upper = String.upcase(canonical)
      subject = uniq("sub-case")
      {:ok, req} = Grants.request(%{subject_id: subject, requestor_id: uniq("req"), reason: "support case", org_id: upper})
      {:ok, grant} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: upper})
      {:ok, _} = Grants.revoke(grant.id, %{org_id: upper})

      for event <- ["requested", "granted", "revoked"] do
        assert [_] = lifecycle(canonical, subject, event), "#{event} is not in the canonical org chain"
        assert lifecycle(upper, subject, event) == [], "#{event} was chained under the raw spelling"
      end

      assert {:ok, %{entries: _}} = AuditChain.verify_chain(canonical)
    end

    test "the engine's own approve path (Samen.Approvals.approve/3) files granted under the request's org too" do
      canonical = Ecto.UUID.generate()
      upper = String.upcase(canonical)
      subject = uniq("sub-engine")
      {:ok, req} = Grants.request(%{subject_id: subject, requestor_id: uniq("req"), reason: "support case", org_id: canonical})

      {:ok, approval} =
        Samen.Approvals.request(%{
          org_id: canonical,
          kind: "pii_reveal",
          subject_ref: Samen.Reveal.ApprovalHandler.subject_ref(req),
          requested_by: req.requestor_id
        })

      assert {:ok, _, %{grant_id: _}} = Samen.Approvals.approve(approval.id, uniq("appr"), window_minutes: 5, org_id: upper)

      assert [_] = lifecycle(canonical, subject, "granted")
      assert lifecycle(upper, subject, "granted") == []
    end

    test "approve refuses a caller org that is not the request's (control: its own org approves)" do
      org = Ecto.UUID.generate()
      {:ok, req} = Grants.request(%{subject_id: uniq("sub-ap"), requestor_id: uniq("req"), reason: "support case", org_id: org})

      assert {:error, :org_mismatch} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: Ecto.UUID.generate()})
      assert {:ok, %RevealGrant{}} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: org})
    end
  end

  describe "a request that already has an org" do
    test "a different org that holds an approval for the same ref is still refused; nothing is opened or decided in it" do
      a = Ecto.UUID.generate()
      b = Ecto.UUID.generate()
      subject = uniq("sub-two-orgs")
      {:ok, req} = Grants.request(%{subject_id: subject, requestor_id: uniq("req"), reason: "support case", org_id: a})
      ref = Samen.Reveal.ApprovalHandler.subject_ref(req)

      {:ok, in_b} =
        Samen.Approvals.request(%{org_id: b, kind: "pii_reveal", subject_ref: ref, requested_by: req.requestor_id})

      b_before = approvals_in(b, ref)

      assert {:error, :org_mismatch} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: b})

      assert @repo.get(RevealRequest, req.id).org_id == a
      assert @repo.get(RevealRequest, req.id).status == "pending"
      assert @repo.all(from(g in RevealGrant, where: g.request_id == ^req.id)) == []
      assert approvals_in(b, ref) == b_before
      assert {:ok, %{state: :pending}} = Samen.Approvals.get(in_b.id)

      # control: its own org approves
      assert {:ok, %RevealGrant{}} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: a})
    end

    defp approvals_in(org, ref) do
      {:ok, refs} = Samen.Approvals.subject_refs_with_approval(org, "pii_reveal", [ref])
      {MapSet.member?(refs, ref), @repo.aggregate(from(a in SamenCore.Support.ApprovalsFixture.Approval, where: a.org_id == ^org and a.subject_ref == ^ref), :count)}
    end
  end

  describe "a request filed with no org (legacy row)" do
    defp legacy_request do
      {:ok, req} = Grants.request(%{subject_id: uniq("sub-legacy"), requestor_id: uniq("req"), reason: "support case"})
      assert req.org_id == nil
      req
    end

    defp open_approval(req, org) do
      {:ok, _} =
        Samen.Approvals.request(%{
          org_id: org,
          kind: "pii_reveal",
          subject_ref: Samen.Reveal.ApprovalHandler.subject_ref(req),
          requested_by: req.requestor_id
        })
    end

    test "an org that holds no approval for the request is refused; the org that does approves (control)" do
      req = legacy_request()
      other = Ecto.UUID.generate()
      org = Ecto.UUID.generate()
      open_approval(req, org)

      assert {:error, :org_mismatch} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: other})
      assert @repo.get(RevealRequest, req.id).org_id == nil
      assert @repo.get(RevealRequest, req.id).status == "pending"

      capture_log(fn -> assert {:ok, %RevealGrant{}} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: String.upcase(org)}) end)
    end

    test "an unreadable approvals store is not 'the org holds the approval': refused, request org still NULL, no grant" do
      req = legacy_request()
      org = Ecto.UUID.generate()
      open_approval(req, org)

      log =
        capture_log(fn ->
          assert {:error, :org_mismatch} =
                   Grants.approve(req, %{
                     granted_by: uniq("appr"),
                     org_id: org,
                     approval_resource: SamenCore.Support.UnreadableApproval
                   })
        end)

      # the failed read is reported by the approvals read itself, not swallowed
      assert log =~ "approval_subject_refs"
      assert @repo.get(RevealRequest, req.id).org_id == nil
      assert @repo.all(from(g in RevealGrant, where: g.request_id == ^req.id)) == []

      # control: the readable store, same call, approves
      capture_log(fn -> assert {:ok, %RevealGrant{}} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: org}) end)
    end

    test "adopting an org touches only this request: another legacy request keeps no org" do
      req = legacy_request()
      other = legacy_request()
      org = Ecto.UUID.generate()
      open_approval(req, org)

      capture_log(fn -> assert {:ok, %RevealGrant{}} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: org}) end)

      assert @repo.get(RevealRequest, req.id).org_id == org
      assert @repo.get(RevealRequest, other.id).org_id == nil
      assert @repo.get(RevealRequest, other.id).status == "pending"
    end

    test "a non-UUID org is no org: refused with org_mismatch, nothing raised, no grant" do
      req = legacy_request()
      assert {:error, :org_mismatch} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: "not-a-uuid"})
      assert @repo.get(RevealRequest, req.id).org_id == nil
      assert @repo.all(from(g in RevealGrant, where: g.request_id == ^req.id)) == []
    end

    test "after the approve the request row carries the org, and granted and revoked share one chain; revoke naming it succeeds" do
      req = legacy_request()
      org = Ecto.UUID.generate()
      open_approval(req, org)

      capture_log(fn ->
        assert {:ok, %RevealGrant{} = grant} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: org})
        assert @repo.get(RevealRequest, req.id).org_id == org
        assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id, %{org_id: org})
      end)

      assert [_] = lifecycle(org, req.subject_id, "granted")
      assert [_] = lifecycle(org, req.subject_id, "revoked")
      assert lifecycle(AuditChain.global_org(), req.subject_id, "revoked") == []
    end
  end

  describe "a revoked grant with no audit row (data from before the row was written with the revoke)" do
    test "the chain step writes the missing row, chains a reconciled event once, and reports it" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)
      {:ok, _} = Grants.revoke(grant.id, %{chain: :later})
      @repo.query!("DELETE FROM rvl_reveal_audit WHERE rvl_grant_id = $1 AND rvl_event = 'revoked'", [Ecto.UUID.dump!(grant.id)])
      assert Grants.audit_for(subject) |> Enum.filter(&(&1.event == "revoked")) == []

      log = capture_log(fn -> assert :ok = Grants.chain_lifecycle_event(grant.id) end)

      assert log =~ "reveal_audit_row_reconciled"
      assert [%{actor_id: "system:reconcile"}] = Grants.audit_for(subject) |> Enum.filter(&(&1.event == "revoked"))
      assert [detail] = lifecycle(org, subject, "revoked")
      assert detail =~ "reconciled"
      assert :already = Grants.chain_lifecycle_event(grant.id)
    end
  end

  describe "the sweep" do
    test "revokes an expired, unrevoked grant whose job never ran, then chains it; leaves a live one alone" do
      org = Ecto.UUID.generate()
      {subject, expired} = granted(org)
      {_, live} = granted(org)
      past = DateTime.add(DateTime.utc_now(), -3600, :second) |> DateTime.truncate(:microsecond)
      @repo.query!("UPDATE rvg_reveal_grant SET rvg_expires_at = $1 WHERE rvg_id = $2", [past, Ecto.UUID.dump!(expired.id)])

      assert %{failed: 0} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo)
      assert %{failed: 0} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo)

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, expired.id)
      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, live.id)
      assert [_] = lifecycle(org, subject, "expired")
      assert :ok = Samen.Reveal.ExpirySweepWorker.perform(%Oban.Job{args: %{}})
    end

    test "a failing grant is counted and reported and does not block the rest of the batch" do
      org = Ecto.UUID.generate()
      {s1, g1} = granted(org)
      {s2, g2} = granted(org)
      {:ok, _} = Grants.revoke(g1.id, %{chain: :later})
      {:ok, _} = Grants.revoke(g2.id, %{chain: :later})
      poison = g1.id

      chain_fun = fn id ->
        if id == poison, do: raise("boom"), else: Grants.chain_lifecycle_event(id)
      end

      log = capture_log(fn -> assert %{failed: 1} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo, chain_fun: chain_fun) end)
      assert log =~ "reveal_sweep_grant"
      assert lifecycle(org, s1, "revoked") == []
      assert [_] = lifecycle(org, s2, "revoked")
    end

    test "failing grants at the head do not starve a good one after them, and outcomes are counted exactly" do
      org = Ecto.UUID.generate()
      grants = for _ <- 1..4, do: granted(org)

      for {_s, g} <- grants, do: {:ok, _} = Grants.revoke(g.id, %{chain: :later})

      [{s1, g1}, {s2, g2}, {s3, _g3}, {s4, _g4}] = grants
      base = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      for {{_s, g}, i} <- Enum.with_index(grants) do
        at = DateTime.add(base, -(10 - i), :minute)
        @repo.query!("UPDATE rvg_reveal_grant SET rvg_revoked_at = $1 WHERE rvg_id = $2", [at, Ecto.UUID.dump!(g.id)])
      end

      bad = [g1.id, g2.id]

      chain_fun = fn id -> if id in bad, do: {:error, :boom}, else: Grants.chain_lifecycle_event(id) end

      capture_log(fn ->
        # a batch of 2 holds the two failing grants at the head; the good ones are in the batches after them
        assert %{failed: 2, chained: n, already: 0} =
                 Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo, chain_fun: chain_fun, batch_size: 2, max_batches: 4)

        assert n >= 2
      end)

      assert lifecycle(org, s1, "revoked") == []
      assert lifecycle(org, s2, "revoked") == []
      assert [_] = lifecycle(org, s3, "revoked")
      assert [_] = lifecycle(org, s4, "revoked")
    end

    test "outcomes are counted exactly: an `:already` answer is `already`, not `chained`; a `:not_revoked` is neither" do
      org = Ecto.UUID.generate()
      {_s1, g1} = granted(org)
      {_s2, g2} = granted(org)
      {:ok, _} = Grants.revoke(g1.id, %{chain: :later})
      {:ok, _} = Grants.revoke(g2.id, %{chain: :later})

      answers = %{g1.id => :already, g2.id => :not_revoked}
      chain_fun = fn id -> Map.get(answers, id, :already) end

      report = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo, chain_fun: chain_fun)
      assert report.chained == 0
      assert report.already >= 1
      assert report.failed == 0
    end

    test "an unchained grant revoked before the window is reported by name" do
      org = Ecto.UUID.generate()
      {_subject, grant} = granted(org)
      {:ok, _} = Grants.revoke(grant.id, %{chain: :later})
      old = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second) |> DateTime.truncate(:microsecond)
      @repo.query!("UPDATE rvg_reveal_grant SET rvg_revoked_at = $1 WHERE rvg_id = $2", [old, Ecto.UUID.dump!(grant.id)])

      log =
        capture_log(fn ->
          assert %{beyond_window: n} = Samen.Reveal.ExpirySweepWorker.sweep(repo: @repo, check_beyond_window: true)
          assert n >= 1
        end)

      assert log =~ "reveal_chain_unchained_beyond_window"
    end

    test "is on the default crontab" do
      assert Enum.any?(Samen.Jobs.default_crontab(), fn {_, w} -> w == Samen.Reveal.ExpirySweepWorker end)
    end
  end

  describe "idempotence" do
    test "a second revoke returns the grant and writes no second event" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      assert {:ok, first} = Grants.revoke(grant.id, %{org_id: org})
      count = chain_count(org)
      rows = @repo.aggregate(from(a in Samen.Reveal.RevealAudit, where: a.grant_id == ^grant.id), :count)

      assert {:ok, second} = Grants.revoke(grant.id, %{org_id: org})

      assert second.revoked_at == first.revoked_at
      assert chain_count(org) == count
      assert @repo.aggregate(from(a in Samen.Reveal.RevealAudit, where: a.grant_id == ^grant.id), :count) == rows
      assert [_] = lifecycle(org, subject, "revoked")
    end

    test "an unknown grant is {:error, :not_found}" do
      assert {:error, :not_found} = Grants.revoke(Ecto.UUID.generate())
    end
  end
end
