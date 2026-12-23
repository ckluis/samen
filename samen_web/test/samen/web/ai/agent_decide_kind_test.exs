defmodule Samen.Web.AI.AgentDecideKindTest do
  @moduledoc """
  ADR-056 D4 / ADR-047 §5.3: the agent page's decision function (`Samen.Web.AI.AgentReads.decide/3`) decides an agent write
  proposal and no other kind of approval. The engine is the real one (`Samen.WebTest.Approvals.wire!/1`); the proposal's
  handler is a stand-in, because what is proven here is which approvals reach the engine.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Reveal.{Grants, RevealGrant, RevealRequest}
  alias Samen.Web.AI.AgentReads
  alias Samen.WebTest.Approvals.Approval
  alias Samen.WebTest.Repo

  defmodule Handler do
    @moduledoc false
    @behaviour Samen.Approvals.Handler
    @impl true
    def on_approve(_approval, _ctx), do: {:ok, %{}}
  end

  setup do
    Samen.WebTest.Approvals.wire!(%{"ai_agent_write" => {:tenant, Handler}})
    %{org_id: Ash.UUID.generate()}
  end

  defp proposal!(org_id) do
    {:ok, approval} =
      Samen.Approvals.request(%{org_id: org_id, kind: "ai_agent_write", subject_ref: "samen:atn:#{Ash.UUID.generate()}", requested_by: "ai-principal"})

    approval
  end

  defp state(approval), do: Ash.get!(Approval, approval.id, authorize?: false).state

  test "a pii_reveal approval id is refused by the agent decide path", %{org_id: org_id} do
    {:ok, req} = Grants.request(%{subject_id: Ash.UUID.generate(), requestor_id: "op-1", reason: "ticket 1", org_id: org_id})
    [row] = Grants.pending_for_org(org_id)

    for action <- [:approve, :reject],
        do: assert({:error, :not_an_agent_proposal} = AgentReads.decide(action, row.approval_id, "person-2"))

    assert Repo.all(RevealGrant) == []
    assert Repo.get!(RevealRequest, req.id).status == "pending"
    assert [%{request_id: _}] = Grants.pending_for_org(org_id), "the reveal request is still in its own queue"

    # positive control: a write proposal is decided, both ways
    approved = proposal!(org_id)
    assert {:ok, _} = AgentReads.decide(:approve, to_string(approved.id), "person-2")
    assert state(approved) == :approved

    rejected = proposal!(org_id)
    assert {:ok, _} = AgentReads.decide(:reject, to_string(rejected.id), "person-2")
    assert state(rejected) == :rejected
  end

  test "an id that names no approval is refused", %{org_id: org_id} do
    assert {:error, :not_found} = AgentReads.decide(:approve, Ash.UUID.generate(), "person-2")
    assert {:ok, _} = AgentReads.decide(:approve, to_string(proposal!(org_id).id), "person-2")
  end
end
