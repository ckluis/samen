defmodule Samen.RevealRevokeAuditOrgTest do
  @moduledoc """
  A revoked (or expired) reveal grant is recorded in the audit chain of ITS OWN organisation: the org comes from the
  request the grant was approved from, never from the caller; a caller naming another org is refused; the update and
  the strict audit write are one transaction (no revoke without its record); a second revoke writes nothing.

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

    test "the auto-revoke worker writes the expired event into the org's chain" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      assert :ok = Samen.Reveal.AutoRevokeWorker.perform(%Oban.Job{args: %{"grant_id" => grant.id}})

      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
      assert [_] = lifecycle(org, subject, "expired")
      assert lifecycle(AuditChain.global_org(), subject, "expired") == []
    end
  end

  describe "a mismatched caller org is refused" do
    test "another org: refused, nothing written, grant still live; its own org (control) revokes" do
      org = Ecto.UUID.generate()
      other = Ecto.UUID.generate()
      {subject, grant} = granted(org)
      mine = chain_count(org)
      theirs = chain_count(other)
      globals = chain_count(AuditChain.global_org())

      assert {:error, :org_mismatch} = Grants.revoke(grant.id, %{org_id: other})

      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, grant.id)
      assert {chain_count(org), chain_count(other), chain_count(AuditChain.global_org())} == {mine, theirs, globals}
      assert lifecycle(org, subject, "revoked") == []

      assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id, %{org_id: org})
    end

    test "naming an org for a grant that has none is refused" do
      {_subject, grant} = granted(nil)
      assert {:error, :org_mismatch} = Grants.revoke(grant.id, %{org_id: Ecto.UUID.generate()})
      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, grant.id)
    end
  end

  describe "atomic with the audit write" do
    test "audit down: the grant is NOT revoked and the caller gets the error; audit up: it revokes" do
      org = Ecto.UUID.generate()
      {subject, grant} = granted(org)

      FaultRepo.fail([:probe])
      capture_log(fn -> assert {:error, :audit_chain_unavailable} = Grants.revoke(grant.id, %{repo: FaultRepo}) end)
      FaultRepo.heal()

      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, grant.id)
      assert lifecycle(org, subject, "revoked") == []

      assert {:ok, %RevealGrant{revoked_at: %DateTime{}}} = Grants.revoke(grant.id, %{repo: FaultRepo})
      assert [_] = lifecycle(org, subject, "revoked")
    end

    test "the expiry worker leaves the grant live and fails the job when the audit is down" do
      org = Ecto.UUID.generate()
      {_subject, grant} = granted(org)

      FaultRepo.fail([:probe])
      capture_log(fn -> assert {:error, _} = Grants.auto_revoke(grant.id, %{repo: FaultRepo}) end)
      FaultRepo.heal()

      assert %RevealGrant{revoked_at: nil} = @repo.get(RevealGrant, grant.id)
      assert :ok = Samen.Reveal.AutoRevokeWorker.perform(%Oban.Job{args: %{"grant_id" => grant.id}})
      assert %RevealGrant{revoked_at: %DateTime{}} = @repo.get(RevealGrant, grant.id)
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
