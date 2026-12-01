defmodule Samen.RevealRevokeAuditOrgTest do
  @moduledoc """
  A revoked (or expired) reveal grant is recorded in the audit chain of ITS OWN organisation, and removing access never
  depends on that chain: the org comes from the request the grant was approved from, never from the caller; a caller
  naming another org gets `:not_found`; the revoke ALWAYS commits, with its event written in the same transaction when
  the chain is up and parked for `Samen.BreakGlass.Reconciliation` (carrying the grant's org) when it is not; a second
  revoke writes nothing; the row lock makes two revokes one.

  Every refusal is paired with a positive control through the same call.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Samen.{AuditChain, FaultRepo}
  alias Samen.Reveal.{Grants, RevealGrant}

  @repo SamenCore.TestRepo

  setup do
    Samen.TestSandbox.shared!(@repo)
    FaultRepo.heal()

    # the per-test local audit file where a parked event waits for the reconciler
    path = Path.join(System.tmp_dir!(), "reveal_revoke_#{System.unique_integer([:positive])}.local")
    File.rm_rf!(path)
    prior = Application.get_env(:samen_core, :break_glass_local_audit_path)
    Application.put_env(:samen_core, :break_glass_local_audit_path, path)

    on_exit(fn ->
      FaultRepo.heal()
      File.rm_rf!(path)
      if prior, do: Application.put_env(:samen_core, :break_glass_local_audit_path, prior), else: Application.delete_env(:samen_core, :break_glass_local_audit_path)
    end)

    {:ok, path: path}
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

    test "the auto-revoke worker writes the expired event into the org's chain" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      assert :ok = Samen.Reveal.AutoRevokeWorker.perform(%Oban.Job{args: %{"grant_id" => grant.id}})

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
      assert [_] = lifecycle(org, subject, "expired")
      assert lifecycle(AuditChain.global_org(), subject, "expired") == []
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

  describe "removing access never depends on the audit chain" do
    test "audit down: the revoke commits, the event is parked with the grant's org, and reconcile chains it there",
         %{path: path} do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      FaultRepo.fail([:probe])

      capture_log(fn ->
        assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id, %{repo: FaultRepo})
      end)

      FaultRepo.heal()

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
      assert lifecycle(org, subject, "revoked") == []
      assert {:ok, [%{org_id: parked_org, action: "revoked"}]} = Samen.BreakGlass.LocalAudit.entries(path: path)
      assert parked_org == org

      assert {:ok, %{anchored: 1}} = Samen.BreakGlass.Reconciliation.reconcile(repo: @repo, path: path)

      assert [_] = lifecycle(org, subject, "revoked")
      assert [_] = ledger(org, subject, "revoked")
      assert lifecycle(AuditChain.global_org(), subject, "revoked") == []
      assert {:ok, %{entries: _}} = AuditChain.verify_chain(org)
    end

    test "the auto-revoke worker, run under the same outage, expires the grant and parks its event", %{path: path} do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      prior = Application.get_env(:samen_core, :reveal_grant_repo)
      Application.put_env(:samen_core, :reveal_grant_repo, FaultRepo)
      on_exit(fn -> Application.put_env(:samen_core, :reveal_grant_repo, prior) end)

      FaultRepo.fail([:probe])

      capture_log(fn ->
        assert :ok = Samen.Reveal.AutoRevokeWorker.perform(%Oban.Job{args: %{"grant_id" => grant.id}})
      end)

      FaultRepo.heal()

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
      assert lifecycle(org, subject, "expired") == []
      assert {:ok, %{anchored: 1}} = Samen.BreakGlass.Reconciliation.reconcile(repo: @repo, path: path)
      assert [_] = lifecycle(org, subject, "expired")
      assert lifecycle(AuditChain.global_org(), subject, "expired") == []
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

    test "approve refuses a caller org that is not the request's (control: its own org approves)" do
      org = Ecto.UUID.generate()
      {:ok, req} = Grants.request(%{subject_id: uniq("sub-ap"), requestor_id: uniq("req"), reason: "support case", org_id: org})

      assert {:error, :org_mismatch} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: Ecto.UUID.generate()})
      assert {:ok, %RevealGrant{}} = Grants.approve(req, %{granted_by: uniq("appr"), org_id: org})
    end
  end

  describe "the expiry sweep" do
    test "revokes an expired, unrevoked grant whose job never ran; leaves a live one alone" do
      org = Ecto.UUID.generate()
      {subject, expired} = granted(org)
      {_, live} = granted(org)
      past = DateTime.add(DateTime.utc_now(), -3600, :second) |> DateTime.truncate(:microsecond)
      @repo.query!("UPDATE rvg_reveal_grant SET rvg_expires_at = $1 WHERE rvg_id = $2", [past, Ecto.UUID.dump!(expired.id)])

      assert :ok = Samen.Reveal.ExpirySweepWorker.perform(%Oban.Job{args: %{}})

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, expired.id)
      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, live.id)
      assert [_] = lifecycle(org, subject, "expired")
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
