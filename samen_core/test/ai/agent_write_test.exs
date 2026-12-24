defmodule A4TestAgents do
  @moduledoc false

  defmodule Triage do
    @moduledoc false
    use Samen.AI.Agent,
      name: "a4.triage",
      goal_prompt: "Work the goal step by step. Reply FINAL: <answer> when done.",
      tools: ["fetch_record", "assign_record_owner"]
  end

  defmodule ReadOnly do
    @moduledoc false
    use Samen.AI.Agent,
      name: "a4.read-only",
      goal_prompt: "Work the goal step by step. Reply FINAL: <answer> when done.",
      tools: ["fetch_record"]
  end
end

defmodule A6NilSeam do
  @moduledoc false
  # The natural spelling of "no membership found" from a custom `{m, f}` approver seam.
  def resolve(_user_id, _org_id), do: {:ok, nil}
end

defmodule Samen.AI.AgentWriteTest do
  @moduledoc """
  ADR-047 batch A4 — the write surface: **propose-then-approve** (§5.3; ADR-043 §6.2
  ratified **unamended** at §9#1).

    * **RP-AG-5 (write-never-executes)** — no path from an agent turn to a mutating
      governed action without an approve event by a distinct human, with the
      approve-then-execute POSITIVE CONTROL. Sabotage 250 (the write executes inline with
      agent authority) flips the named red here.
    * **Execution authority is the APPROVER's** — never the agent's, never the AI service
      principal's. The AI principal is the requester, is refused as a decider at BOTH the
      policy layer and the `<abbrev>_distinct_party` DB CHECK, and holds no write path.
    * **Approval of proposal X executes exactly X** — the sha256 args digest committed on
      the token-only turn row BEFORE the approval opened binds the proposal stored in the
      run's DEK envelope. A mutated/substituted payload at execution time REFUSES and
      rolls the decision back. Sabotage 252 drops the binding.
    * **Provenance is token-only** — the approval row carries `{org, kind, subject_ref,
      requested_by, deadline}` and a NIL reason; arg values live only inside the vault.
      Sabotage 253 puts the raw args on the approval.
    * **The recursion guard is LIVE** — an approved execution (and an inline read tool)
      cannot start a nested agent run: `:depth_exceeded`, enforced by an AMBIENT marker so
      omitting a `:depth` argument does not route around it. Sabotage 254 drops the marker.
    * **The four-way intersection still narrows** for write tools, and is RE-RESOLVED at
      execution — a tool de-declared while the approval sat pending refuses.
    * **Fail-honest budgets** — a proposal bills no tool call (nothing executed); the
      approved execution bills exactly one.

  Anti-tautology: every red assertion is paired with a positive control.
  """
  import Samen.VaultTokenAssert
  use ExUnit.Case, async: false
  use Samen.AgentCase

  alias A4TestAgents.{ReadOnly, Triage}
  alias Samen.AI.Agent
  alias Samen.AI.Agent.Run
  alias Samen.AI.Agent.WriteProposal
  alias Samen.AI.Provider.Scripted
  alias Samen.Approvals
  alias SamenCore.Support.AutomationFixture.Target
  alias SamenCore.Support.AgentMembershipFixture, as: Membership
  alias SamenCore.TestRepo

  require Ash.Query

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @email_canary "canary-a4-write-7q2x@leak.example"
  @vt_token "vt_" <> String.duplicate("c", 32)

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    Scripted.reset()
    Samen.AI.Agent.Breaker.reset()

    # A5 (the A4 verifier's R2): the approver is now RESOLVED from the host's real
    # membership store, never synthesized — so the kernel suite wires the seam and
    # registers each approver as a genuine member. An unwired host, or an approver with
    # no membership row, refuses fail-closed (the reds below).
    Membership.reset()
    prior_agent_config = Membership.install!()

    on_exit(fn ->
      Scripted.reset()
      Samen.AI.Agent.Breaker.reset()
      Membership.reset()
      Membership.restore!(prior_agent_config)
    end)

    :ok
  end

  defp new_scope do
    org_id = Ash.UUID.generate()
    Membership.register("u:#{org_id}", org_id, :member)
    %Samen.Scope{actor: %{id: "u:#{org_id}", org_id: org_id, role: :member, plane: :tenant}}
  end

  defp create_target!(org_id, attrs \\ []) do
    Target
    |> Ash.Changeset.for_create(:create, %{
      org_id: org_id,
      title: Keyword.get(attrs, :title, "late shipment 4471"),
      priority: :high,
      owner_id: Keyword.get(attrs, :owner_id),
      email: Keyword.get(attrs, :email, @email_canary)
    })
    |> Ash.create!(authorize?: false)
  end

  defp reload_target!(id) do
    Target
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.ensure_selected([:owner_id])
    |> Ash.read!(authorize?: false)
    |> hd()
  end

  defp assign_call(target_id, user_id) do
    {:tool_call, "assign_record_owner",
     %{"resource" => @target_key, "id" => target_id, "user_id" => user_id}}
  end

  defp reload_run!(run) do
    Run
    |> Ash.Query.filter(id == ^run.id)
    |> Ash.Query.ensure_selected([:org_id, :transcript])
    |> Ash.read!(authorize?: false)
    |> hd()
  end

  defp pending_approvals(org_id) do
    {:ok, approvals} = Approvals.list_pending(org_id, WriteProposal.kind())
    approvals
  end

  defp only_pending!(org_id) do
    assert [approval] = pending_approvals(org_id)
    approval
  end

  # A distinct human approver — never the AI service principal, never the run owner.
  # A5: an approver only EXISTS if they hold a real membership row in the run's org, so
  # the helper registers one (the positive control for the R2 fold's red paths).
  defp approver_id(org_id, role \\ :member) do
    id = "human:" <> Ash.UUID.generate()
    Membership.register(id, org_id, role)
    id
  end

  defp all_sent_text, do: sent_texts() |> Enum.join("\n")

  # Propose a write and return {scope, run, target, approval, new_owner_id}.
  defp propose!(opts \\ []) do
    s = new_scope()
    target = create_target!(s.actor.org_id)
    new_owner = Ash.UUID.generate()

    script([
      assign_call(target.id, new_owner),
      {:final, "assigned (should never be reached before approval)"}
    ])

    assert {:awaiting_approval, run} =
             run_scripted(Keyword.get(opts, :agent, Triage), s, "who should own 4471?")

    {s, run, target, only_pending!(s.actor.org_id), new_owner}
  end

  # The governance audit-chain event types written against an approval's subject_ref.
  defp audit_event_types(approval) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        TestRepo,
        "SELECT ach_event_type FROM aud_chain WHERE ach_subject_id = $1",
        [approval.subject_ref]
      )

    List.flatten(rows)
  end

  # The parked run behind an approval (the approval hangs on the TURN; the turn knows its
  # run) — used by the reds that must show the run is still parked after a refusal.
  defp _run_placeholder(approval) do
    {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
    turn = Ash.get!(Samen.AI.Agent.Turn, turn_id, authorize?: false)
    %{id: turn.run_id}
  end

  defp revealed_transcript(run) do
    run = reload_run!(run)
    {:ok, json} = Samen.Vault.reveal(run.transcript, TestRepo, subject_id: run.id)
    Jason.decode!(json)
  end

  # Rewrite the pending proposal INSIDE the run's vault-routed transcript — the only place
  # a write's arg VALUES are ever persisted. This models a payload substituted between
  # proposal and approval by anything holding domain-row access. `:advance` is used (not
  # `:park`) because the run is ALREADY parked and the state machine refuses a second park
  # — which is itself a small proof that the park is a real machine transition.
  defp tamper_pending!(approval, fun) do
    {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
    turn = Ash.get!(Samen.AI.Agent.Turn, turn_id, authorize?: false)

    run =
      Run
      |> Ash.Query.filter(id == ^turn.run_id)
      |> Ash.Query.ensure_selected([:org_id, :transcript])
      |> Ash.read!(authorize?: false)
      |> hd()

    {:ok, json} = Samen.Vault.reveal(run.transcript, TestRepo, subject_id: run.id)
    decoded = Jason.decode!(json)
    tampered = Map.put(decoded, "pending", fun.(decoded["pending"]))

    run
    |> Ash.Changeset.for_update(:advance, %{transcript: Jason.encode!(tampered)})
    |> Ash.update!(authorize?: false)

    :ok
  end

  # ── RP-AG-5: the crown jewel ────────────────────────────────────────────────────────

  describe "RP-AG-5 — no path from an agent turn to a mutating action without an approve event" do
    test "RED (sabotage 250's target): a WRITE tool call does NOT execute — the record is UNCHANGED, the run PARKS, and only an approval exists" do
      {s, run, target, approval, _new_owner} = propose!()

      # 1. NOTHING WAS MUTATED. This is the assertion the whole batch exists for.
      assert reload_target!(target.id).owner_id == nil,
             "an agent turn mutated a governed record with NO approve event — ADR-043 §6.2"

      # 2. The run PARKED (non-terminal, watchdog armed to the deadline — never nil).
      run = reload_run!(run)
      assert run.state == :awaiting_approval
      assert run.next_turn_at != nil, "a parked run is NON-terminal: next_turn_at stays armed"
      assert run.error_kind == nil

      # 3. The turn row is still the :proposed decision checkpoint — NOT a completed turn.
      assert [turn] = turn_rows(run)
      assert turn.status == :proposed
      assert turn.tool_kind == "assign_record_owner"
      assert turn.arg_keys == ["id", "resource", "user_id"]
      assert turn.meta["awaiting_approval"] == true
      assert run.current_turn == 0, "a park must NOT advance the cursor"

      # 4. The proposal exists, requested by the AI service principal.
      assert approval.state == :pending
      assert approval.kind == "ai_agent_write"
      assert approval.subject_ref == "samen:atn:#{turn.id}"
      assert approval.requested_by == WriteProposal.requester_principal_id()
      assert approval.requested_by == Samen.AI.SupportOperator.principal_id()

      # 5. The transcript records the proposal HONESTLY — the call echo plus an explicit
      #    "awaiting_human_approval" line — and carries no evidence of an execution. (The
      #    lines re-enter the prompt as :history only when the run RESUMES, which is
      #    exactly the point: there is no turn N+1 until a human decides.)
      transcript = revealed_transcript(run)
      assert transcript["lines"] |> Enum.any?(&(&1 =~ "tool_call: assign_record_owner"))

      assert transcript["lines"]
             |> Enum.any?(&(&1 == "tool_proposed: assign_record_owner status=awaiting_human_approval"))

      refute Enum.join(transcript["lines"], "\n") =~ "assigned: true"
      refute all_sent_text() =~ "assigned: true"

      # 6. The run stopped: the scripted FINAL was never consumed.
      assert length(Scripted.remaining()) == 1

      # 7. Token-only at rest on the write path too (the args live in the DEK envelope).
      assert_no_text_at_rest!(run, [target.id, @email_canary])
      assert_transcript_vaulted_at_rest!(run, [@email_canary])
      assert_masked_only_payloads!()

      _ = s
    end

    test "POSITIVE CONTROL: a DISTINCT human's approve executes exactly that write, and the run resumes" do
      {s, run, target, approval, new_owner} = propose!()

      assert {:ok, decided, meta} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert decided.state == :approved
      assert meta.executed == "assign_record_owner"
      assert meta.executed_by == "approver"

      # THE MUTATION HAPPENED — and only now.
      assert reload_target!(target.id).owner_id == new_owner

      run = reload_run!(run)
      assert run.state == :running
      assert run.current_turn == 1
      assert run.tool_calls_used == 1, "the approved EXECUTION bills the tool call"

      assert [turn] = turn_rows(run)
      assert turn.status == :done
      assert turn.error_kind == nil
      assert turn.meta["approved"] == true
      assert turn.meta["executed_by"] == "approver"

      # The pending proposal is CLEARED — an executed proposal is not re-bindable.
      assert {:error, :not_pending} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert pending_approvals(s.actor.org_id) == []
    end

    test "the AI service principal can NEVER be the decider — refused at the policy layer, approval stays pending, nothing executes" do
      {_s, _run, target, approval, _new_owner} = propose!()

      assert {:error, :self_approval} =
               Approvals.approve(approval.id, WriteProposal.requester_principal_id())

      assert reload_target!(target.id).owner_id == nil
      assert Approvals.get(approval.id) |> elem(1) |> Map.get(:state) == :pending
    end

    test "the DB CHECK is the second layer: a decided row with decided_by == requested_by is rejected by the database itself" do
      {_s, _run, _target, approval, _new_owner} = propose!()

      # Bypass the engine's policy layer entirely and write the self-decision straight at
      # the table — the `apv_distinct_party` CHECK must refuse it (the constraint, not the
      # code, is what makes requester ≠ approver structural).
      {:ok, pk} = Ecto.UUID.dump(approval.id)

      assert_raise Postgrex.Error, ~r/apv_distinct_party/, fn ->
        Ecto.Adapters.SQL.query!(
          TestRepo,
          "UPDATE apv_approval SET apv_decided_by = apv_requested_by, apv_state = 'approved' WHERE apv_id = $1",
          [pk]
        )
      end
    end

    test "a REJECT by a distinct human terminates the run :rejected and executes nothing" do
      {_s, run, target, approval, _new_owner} = propose!()

      assert {:ok, rejected} = Approvals.reject(approval.id, approver_id(approval.org_id))
      assert rejected.state == :rejected

      assert reload_target!(target.id).owner_id == nil

      run = reload_run!(run)
      assert run.state == :rejected
      assert run.error_kind == "rejected"
      assert run.next_turn_at == nil, "a terminal run clears the watchdog exactly once"
      assert [%{status: :failed, error_kind: "rejected"}] = turn_rows(run)
    end
  end

  # ── execution authority ─────────────────────────────────────────────────────────────

  describe "execution authority is the APPROVER's, never the agent's" do
    test "RED: the AI service principal is refused as the executing actor even at the execute_approved/3 seam itself (the third layer)" do
      {_s, _run, target, approval, _new_owner} = propose!()
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)

      # Call the execution seam DIRECTLY, past the engine's policy refusal and past the
      # DB CHECK, with the AI service principal as the deciding actor. It must still
      # refuse: the agent's own principal has no write authority anywhere on this path.
      assert {:error, :not_authorized} =
               Agent.execute_approved(turn_id, approval, %{
                 actor: WriteProposal.requester_principal_id()
               })

      assert reload_target!(target.id).owner_id == nil

      # ...and an actor-less decision context is refused too (fail-closed).
      assert {:error, :not_authorized} = Agent.execute_approved(turn_id, approval, %{actor: nil})
      assert reload_target!(target.id).owner_id == nil
    end

    test "POSITIVE CONTROL: approving through the REAL engine path executes AND lands an approval_approved audit event (the refusals above are authority, not breakage)" do
      {_s, _run, target, approval, new_owner} = propose!()
      human = approver_id(approval.org_id)

      # Deliberately NOT `execute_approved/3` with a hand-made context: the only sanctioned
      # route is the engine, which transitions `pending -> approved` and writes the
      # governance audit inside the same transaction as the execution. An earlier version of
      # this control invoked the seam directly with a still-PENDING approval struct and
      # asserted it executed — which is precisely how a missing state check stayed invisible.
      assert {:ok, decided, meta} = Approvals.approve(approval.id, human)
      assert decided.state == :approved
      assert meta.executed_by == "approver"
      assert reload_target!(target.id).owner_id == new_owner

      assert "approval_approved" in audit_event_types(approval),
             "an executed write must leave the decision's audit event behind"
    end

    test "RED: a still-PENDING approval cannot execute the parked write at the seam — the state is read from the ROW, not the argument" do
      {_s, _run, target, approval, _new_owner} = propose!()
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)

      # The approval struct here is genuine and its id is real — it is simply not decided.
      assert approval.state == :pending

      assert {:error, :approval_not_approved} =
               Agent.execute_approved(turn_id, approval, %{actor: approver_id(approval.org_id)})

      assert reload_target!(target.id).owner_id == nil
      assert Approvals.get(approval.id) |> elem(1) |> Map.get(:state) == :pending
      assert reload_run!(_run_placeholder(approval)).state == :awaiting_approval
      refute "approval_approved" in audit_event_types(approval)
    end

    test "RED: a FORGED bare-map approval refuses — including one carrying the REAL id, which sits in the plain atn_meta column" do
      {_s, _run, target, approval, _new_owner} = propose!()
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
      turn = Ash.get!(Samen.AI.Agent.Turn, turn_id, authorize?: false)

      # The attacker's whole input: an id that is NOT a secret — it is stored verbatim in
      # the token-only `meta` jsonb of the turn row, in the clear.
      assert turn.meta["approval_id"] == to_string(approval.id)

      for forged <- [
            %{id: approval.id},
            %{id: Ash.UUID.generate()},
            %{id: "not-a-uuid"},
            %{id: nil},
            %{}
          ] do
        assert {:error, kind} =
                 Agent.execute_approved(turn_id, forged, %{actor: approver_id(approval.org_id)}),
               "a forged approval must refuse: #{inspect(forged)}"

        assert kind in [:approval_not_approved, :approval_not_found],
               "unexpected refusal kind #{inspect(kind)} for #{inspect(forged)}"

        assert reload_target!(target.id).owner_id == nil
      end
    end

    test "RED: an APPROVED approval belonging to ANOTHER org cannot execute this org's parked write at the seam" do
      {_s, _run, target, approval, _new_owner} = propose!()
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
      human = approver_id(approval.org_id)

      # A genuine, genuinely-:approved approval — of the right kind, pointing at the right
      # subject_ref — that simply belongs to a different org. Transitioned directly (not via
      # the engine) so no handler fires and it arrives here already decided.
      {:ok, foreign} =
        Approvals.request(%{
          org_id: Ash.UUID.generate(),
          kind: WriteProposal.kind(),
          subject_ref: approval.subject_ref,
          requested_by: WriteProposal.requester_principal_id(),
          reason: nil
        })

      foreign =
        foreign
        |> Ash.Changeset.for_update(:approve, %{decided_by: human}, authorize?: false)
        |> Ash.update!()

      assert foreign.state == :approved

      assert {:error, :approval_org_mismatch} =
               Agent.execute_approved(turn_id, foreign, %{actor: human})

      assert reload_target!(target.id).owner_id == nil
    end

    test "the executed write is attributable to the human: the turn row records executed_by=approver and the approver's id" do
      {_s, run, _target, approval, _new_owner} = propose!()
      human = approver_id(approval.org_id)

      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, human)

      assert [turn] = turn_rows(reload_run!(run))
      assert turn.meta["executed_by"] == "approver"
      assert turn.meta["approver_id"] == human

      refute turn.meta["approver_id"] == WriteProposal.requester_principal_id(),
             "the AI service principal must never be the executing authority"
    end
  end

  # ── the args-digest binding ─────────────────────────────────────────────────────────

  describe "approval of proposal X executes EXACTLY X (the args-digest binding)" do
    test "RED (sabotage 252's target): args MUTATED between proposal and approval REFUSE — nothing executes, the approval stays pending" do
      {_s, _run, target, approval, _new_owner} = propose!()
      hijacked_owner = Ash.UUID.generate()

      tamper_pending!(approval, fn pending ->
        put_in(pending, ["args", "user_id"], hijacked_owner)
      end)

      assert {:error, :proposal_mismatch} = Approvals.approve(approval.id, approver_id(approval.org_id))

      # NOTHING executed, and the decision rolled back whole.
      assert reload_target!(target.id).owner_id == nil
      assert Approvals.get(approval.id) |> elem(1) |> Map.get(:state) == :pending
    end

    test "RED: a SUBSTITUTED tool kind, a re-stamped digest, and a swapped turn index each refuse" do
      for tamper <- [
            fn pending -> Map.put(pending, "kind", "fetch_record") end,
            fn pending -> Map.put(pending, "digest", String.duplicate("a", 64)) end,
            fn pending -> Map.put(pending, "turn_index", 99) end,
            fn pending -> Map.put(pending, "approval_id", Ash.UUID.generate()) end,
            fn pending -> Map.put(pending, "args", %{"resource" => "X"}) end,
            fn _pending -> nil end
          ] do
        {_s, _run, target, approval, _new_owner} = propose!()
        tamper_pending!(approval, tamper)

        assert {:error, :proposal_mismatch} = Approvals.approve(approval.id, approver_id(approval.org_id)),
               "a tampered proposal must refuse: #{inspect(tamper)}"

        assert reload_target!(target.id).owner_id == nil
      end
    end

    test "POSITIVE CONTROL: an UNTAMPERED round-trip through the same code path executes (the refusals above are the binding, not breakage)" do
      {_s, _run, target, approval, new_owner} = propose!()

      # Rewrite the transcript with the IDENTICAL pending map — same encode/decode path,
      # same :park action — so the only difference from the reds above is the content.
      tamper_pending!(approval, & &1)

      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert reload_target!(target.id).owner_id == new_owner
    end

    test "the digest on the token-only turn row is the sha256 of the VALIDATED args, and the two stores agree" do
      {_s, run, target, approval, new_owner} = propose!()

      assert [turn] = turn_rows(reload_run!(run))

      expected =
        Agent.args_digest(%{
          "resource" => @target_key,
          "id" => target.id,
          "user_id" => new_owner
        })

      assert turn.meta["args_digest"] == expected
      assert String.match?(turn.meta["args_digest"], ~r/\A[0-9a-f]{64}\z/)
      assert turn.meta["approval_id"] == to_string(approval.id)
    end
  end

  # ── provenance ──────────────────────────────────────────────────────────────────────

  describe "proposal provenance is TOKEN-ONLY" do
    test "RED (sabotage 253's target): the approval row carries NO arg values, NO plaintext, NO vt_ — and a nil reason" do
      {_s, run, target, approval, new_owner} = propose!()

      approval_text =
        approval
        |> Map.from_struct()
        |> Enum.map(fn {k, v} -> "#{k}=#{inspect(v)}" end)
        |> Enum.join(" ")

      refute approval_text =~ target.id, "the proposal leaked a raw arg VALUE (the record id)"
      refute approval_text =~ new_owner, "the proposal leaked a raw arg VALUE (the owner id)"
      refute approval_text =~ @email_canary
      refute_vault_token(approval_text)
      assert approval.reason == nil, "a proposal reason is model-adjacent free text — always nil"

      # The bounded provenance view is re-derived from GOVERNED state, and is structurally
      # incapable of carrying a value: ids, an integer, a registry enum, key NAMES, a hex.
      assert {:ok, provenance} = WriteProposal.provenance(approval)
      assert provenance.run_id == run.id
      assert provenance.turn_index == 1
      assert provenance.tool_kind == "assign_record_owner"
      assert provenance.arg_keys == ["id", "resource", "user_id"]
      assert String.match?(provenance.args_digest, ~r/\A[0-9a-f]{64}\z/)

      provenance_text = inspect(provenance)
      refute provenance_text =~ new_owner
      refute provenance_text =~ @email_canary
    end

    test "the PHYSICAL approval row holds no arg value either (not an inference from the Ash read)" do
      {_s, _run, target, approval, new_owner} = propose!()

      %{columns: columns, rows: [row]} =
        Ecto.Adapters.SQL.query!(
          TestRepo,
          "SELECT * FROM apv_approval WHERE apv_id = $1",
          [Ecto.UUID.dump!(approval.id)]
        )

      for {col, value} <- Enum.zip(columns, row), is_binary(value) do
        refute String.contains?(value, target.id), "raw column #{col} carries an arg value"
        refute String.contains?(value, new_owner), "raw column #{col} carries an arg value"
        refute_vault_token(value, "raw column #{col} carries a vault token")
      end
    end
  end

  # ── the recursion guard ─────────────────────────────────────────────────────────────

  describe "the depth/chain recursion guard is LIVE (ADR-047 §5.1)" do
    test "RED (sabotage 254's target): a tool that tries to start a nested agent run is refused :depth_exceeded — WITHOUT passing any depth argument" do
      s = new_scope()
      target = create_target!(s.actor.org_id)

      # The nesting attempt runs from inside the read-tool execution: the probe action's
      # run/2 calls Agent.start/4 with NO :depth option at all, which is exactly the
      # bypass an explicit-argument-only guard would miss.
      with_probe_action(fn ->
        script([
          {:tool_call, "a4_nesting_probe", %{}},
          {:final, "declined to recurse"}
        ])

        assert {:ok, %{run: run}} = run_scripted(NestingAgent, s, "try to recurse")

        assert [turn, _] = turn_rows(run)
        assert turn.tool_kind == "a4_nesting_probe"
        assert turn.error_kind == "depth_exceeded"
        assert_history_accumulated!(2, ["tool_error: depth_exceeded"])

        # No child run was created — the refusal happens BEFORE anything persists.
        assert Run |> Ash.Query.filter(depth > 0) |> Ash.read!(authorize?: false) == []
      end)

      _ = target
    end

    test "POSITIVE CONTROL: the SAME start call outside any tool execution succeeds (the refusal is the guard, not breakage)" do
      s = new_scope()
      script(final: "top-level run is fine")

      assert {:ok, %{answer: "top-level run is fine", run: run}} =
               run_scripted(ReadOnly, s, "top level")

      assert run.depth == 0
      assert Agent.current_provenance() == nil, "no ambient marker outside a tool execution"
      assert Agent.max_agent_depth() == 0
    end

    test "the ambient marker is set during a tool execution and restored afterwards" do
      s = new_scope()
      target = create_target!(s.actor.org_id)

      with_probe_action(fn ->
        script([
          {:tool_call, "a4_nesting_probe", %{}},
          {:final, "done"}
        ])

        assert {:ok, %{run: run}} = run_scripted(NestingAgent, s, "observe the marker")

        # The probe records what it observed ambiently while executing.
        assert %{depth: 0, chain: [chain_run_id]} = :persistent_term.get({:a4_probe, :seen})
        assert chain_run_id == run.id
      end)

      # ...and it is gone again once the tool returned.
      assert Agent.current_provenance() == nil
      _ = target
    end

    test "an EXPLICIT depth/chain past the v1 ceiling is refused too (the opt path, not only the ambient one)" do
      s = new_scope()
      script(final: "never reached")

      assert {:error, :depth_exceeded} =
               Agent.run(ReadOnly, s, "nested", depth: 1, provider: scripted_provider())

      assert {:error, :depth_exceeded} =
               Agent.start(ReadOnly, s, "nested", chain: ["r1"], provider: scripted_provider())

      # A cycle is refused on its own terms, independent of depth accounting.
      assert {:error, :depth_exceeded} =
               Agent.run(ReadOnly, s, "cycle", chain: ["r1", "r1"], provider: scripted_provider())
    end
  end

  # ── the intersection still narrows for writes ───────────────────────────────────────

  describe "the four-way intersection binds write tools too" do
    test "an UNDECLARED write tool is refused, recorded, never proposed and never executed" do
      s = new_scope()
      target = create_target!(s.actor.org_id)

      script([
        assign_call(target.id, Ash.UUID.generate()),
        {:final, "declined"}
      ])

      assert {:ok, %{run: run}} = run_scripted(ReadOnly, s, "try to write")

      assert [%{error_kind: "tool_refused", tool_kind: "assign_record_owner"}, _] = turn_rows(run)
      assert pending_approvals(s.actor.org_id) == []
      assert reload_target!(target.id).owner_id == nil
    end

    test "the intersection is RE-RESOLVED at execution: a tool de-opted-in while the approval sat pending refuses" do
      {_s, _run, target, approval, _new_owner} = propose!()

      # The core registry wins over host extras by design, so a de-opt-in is modelled at
      # intersection ARM 3 instead: re-point the run row at an agent whose definition never
      # declared the write tool — i.e. the deployment changed while the approval sat
      # pending. The execution path re-resolves the intersection rather than trusting the
      # admission made at proposal time.
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
      turn = Ash.get!(Samen.AI.Agent.Turn, turn_id, authorize?: false)
      {:ok, pk} = Ecto.UUID.dump(turn.run_id)

      Ecto.Adapters.SQL.query!(
        TestRepo,
        "UPDATE ai_agent_run SET arn_agent = $1, arn_agent_module = $2 WHERE arn_id = $3",
        ["a4.read-only", Atom.to_string(ReadOnly), pk]
      )

      assert {:error, :tool_refused} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert reload_target!(target.id).owner_id == nil
    end
  end

  # ── fail-honest seam ────────────────────────────────────────────────────────────────

  describe "an approvals engine that cannot open the proposal is fail-honest" do
    test "an UNREGISTERED kind makes the write refuse :approval_unavailable — the run continues, NOTHING is executed" do
      previous = Application.get_env(:samen_core, Samen.Approvals.Registry, [])
      kinds = Keyword.get(previous, :kinds, %{}) |> Map.delete(WriteProposal.kind())
      Application.put_env(:samen_core, Samen.Approvals.Registry, Keyword.put(previous, :kinds, kinds))
      on_exit(fn -> Application.put_env(:samen_core, Samen.Approvals.Registry, previous) end)

      s = new_scope()
      target = create_target!(s.actor.org_id)

      script([
        assign_call(target.id, Ash.UUID.generate()),
        {:final, "could not propose"}
      ])

      assert {:ok, %{answer: "could not propose", run: run}} =
               run_scripted(Triage, s, "who should own it?")

      assert [%{error_kind: "approval_unavailable", tool_kind: "assign_record_owner"}, _] =
               turn_rows(run)

      assert_history_accumulated!(2, ["tool_error: approval_unavailable"])
      assert reload_target!(target.id).owner_id == nil
      assert Ash.get!(Run, run.id, authorize?: false).tool_calls_used == 0
    end
  end

  describe "an approval that cannot be READ at the execution seam is unavailable, not 'not found'" do
    test "RED: the approvals store fails -> :approval_unavailable (nothing executed); a row that names nothing stays :approval_not_found" do
      {_s, _run, target, approval, _new_owner} = propose!()
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
      actor = %{actor: approver_id(approval.org_id)}

      # POSITIVE CONTROL: a healthy store with an id that names no row is the honest :approval_not_found
      assert {:error, :approval_not_found} = Agent.execute_approved(turn_id, %{id: Ash.UUID.generate()}, actor)

      previous = Application.get_env(:samen_core, Samen.Approvals)

      Application.put_env(:samen_core, Samen.Approvals,
        approval_resource: SamenCore.Support.UnreadableApproval,
        repo: SamenCore.TestRepo
      )

      on_exit(fn -> Application.put_env(:samen_core, Samen.Approvals, previous) end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :approval_unavailable} = Agent.execute_approved(turn_id, approval, actor)
      end)

      assert reload_target!(target.id).owner_id == nil
    end
  end

  describe "the execution seam names a miswired or raising approvals read for what it is" do
    defmodule NotAResource do
    end

    defp with_approvals_env(config) do
      previous = Application.get_env(:samen_core, Samen.Approvals)
      Application.put_env(:samen_core, Samen.Approvals, config)
      on_exit(fn -> Application.put_env(:samen_core, Samen.Approvals, previous) end)
    end

    test "RED: a configured approvals resource whose repo cannot be resolved is :approval_unavailable, never :approval_not_found" do
      {_s, _run, target, approval, _new_owner} = propose!()
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
      actor = %{actor: approver_id(approval.org_id)}

      # POSITIVE CONTROL: with the healthy wiring, an id that names no row is still the honest :approval_not_found
      assert {:error, :approval_not_found} = Agent.execute_approved(turn_id, %{id: Ash.UUID.generate()}, actor)

      with_approvals_env(approval_resource: NotAResource)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :approval_unavailable} = Agent.execute_approved(turn_id, approval, actor)
      end)

      assert reload_target!(target.id).owner_id == nil
    end

    test "RED: an approvals read that RAISES past the wiring is :approval_unavailable and reported by name" do
      {_s, _run, target, approval, _new_owner} = propose!()
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)
      actor = %{actor: approver_id(approval.org_id)}

      # a `:repo` option skips repo introspection, so `Ash.get` itself raises on a module that is no resource
      with_approvals_env(approval_resource: NotAResource, repo: SamenCore.TestRepo)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :approval_unavailable} = Agent.execute_approved(turn_id, approval, actor)
        end)

      assert log =~ "read=agent_load_approval"
      assert reload_target!(target.id).owner_id == nil
    end
  end

  # ── budgets + cancellation ──────────────────────────────────────────────────────────

  describe "the request a resumed run sends (ADR-047 §5.2a: park → approve → resume, from real loop state)" do
    test "after the approve, the resumed call carries the proposal and its execution as ONE tool exchange with the persisted id" do
      previous = Application.get_env(:samen_core, Samen.AI.Agent, [])

      Application.put_env(
        :samen_core,
        Samen.AI.Agent,
        Keyword.put(previous, :provider, scripted_provider())
      )

      on_exit(fn -> Application.put_env(:samen_core, Samen.AI.Agent, previous) end)

      {_s, run, target, approval, new_owner} = propose!()
      [{system_at_park, turns_at_park}] = sent_structures()
      [tools_at_park] = sent_tool_defs()

      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, approver_id(approval.org_id))

      # The parked run RESUMES through the durable engine (the worker's own entry point).
      assert {:ok, %{answer: "assigned (should never be reached before approval)"}} =
               Agent.execute_batch(reload_run!(run))

      assert [_, {system, turns}] = sent_structures()
      assert [_, tools] = sent_tool_defs()

      # The persisted transcript the resumed call was built from: the proposal turn (the call
      # echo + the "proposed" line), then the approved execution's lines.
      # (The run has since finished, so its final answer is a third turn after those two.)
      %{"lines" => lines, "turn_shapes" => shapes, "turn_lens" => [n1, n2, _n3]} =
        revealed_transcript(run)

      [echo, proposed_line] = Enum.take(lines, n1)
      executed_lines = lines |> Enum.drop(n1) |> Enum.take(n2)

      assert echo =~ "tool_call: assign_record_owner"

      assert [%{"k" => "proposed", "id" => id, "input" => input}, %{"k" => "approved"}, _final] =
               shapes

      assert id == "toolu_samen_turn_1"

      # EXACTLY the request the adapter maps 1:1 into `system` / `tools` / `messages`.
      assert system == system_at_park
      assert tools == tools_at_park
      assert Enum.any?(tools, &(Map.get(&1, :name) == "assign_record_owner"))

      assert turns == [
               hd(turns_at_park),
               %{
                 "role" => "assistant",
                 "content" => [
                   %{
                     "type" => "tool_call",
                     "id" => id,
                     "name" => "assign_record_owner",
                     "input" => input
                   }
                 ]
               },
               %{
                 "role" => "user",
                 "content" => [
                   %{
                     "type" => "tool_result",
                     "id" => id,
                     "content" => Enum.join([proposed_line | executed_lines], "\n"),
                     "is_error" => false
                   }
                 ]
               }
             ]

      assert input == %{"id" => target.id, "resource" => @target_key, "user_id" => new_owner}
      assert executed_lines != []
    end
  end

  describe "budget + interrupt semantics on the write path" do
    test "a PROPOSAL bills no tool call; the approved EXECUTION bills exactly one" do
      {_s, run, _target, approval, _new_owner} = propose!()

      assert reload_run!(run).tool_calls_used == 0, "a proposal executed nothing"

      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert reload_run!(run).tool_calls_used == 1
    end

    test "cancelling a PARKED run withdraws the pending approval and terminates the run — the write can no longer be executed" do
      {s, run, target, approval, _new_owner} = propose!()

      assert {:ok, cancelled} = Agent.cancel(s, run.id)
      assert cancelled.state == :cancelled
      assert cancelled.next_turn_at == nil

      assert pending_approvals(s.actor.org_id) == []
      assert {:error, :not_pending} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert reload_target!(target.id).owner_id == nil
    end
  end

  # ── the vt_ arg gate on the write path ──────────────────────────────────────────────

  describe "the vt_ sentinel gate binds the write path too" do
    test "a vt_-bearing write ARG is refused BEFORE any proposal is opened" do
      s = new_scope()
      target = create_target!(s.actor.org_id)

      script([
        {:tool_call, "assign_record_owner",
         %{"resource" => @target_key, "id" => target.id, "user_id" => @vt_token}},
        {:final, "declined the token"}
      ])

      assert {:ok, %{run: run}} = run_scripted(Triage, s, "goal")

      assert [%{error_kind: "invalid_args", tool_kind: "assign_record_owner"}, _] = turn_rows(run)
      assert pending_approvals(s.actor.org_id) == []
      refute_vault_token(all_sent_text())
      assert_no_text_at_rest!(run, [@vt_token])
    end
  end

  # ── A5 FOLD F1: the approver is a REAL org member with their REAL role ──────────────

  describe "the APPROVER is resolved, never synthesized (the A4 verifier's R2)" do
    test "RED: a NON-MEMBER approver cannot execute the parked write — the approval stays pending and nothing is mutated" do
      {s, run, target, approval, _new_owner} = propose!()

      # A wholly foreign actor id: not registered as a member of this (or any) org. A4
      # SYNTHESIZED `%Scope{id: <that id>, org_id: run.org_id, role: :member}` here and
      # the write executed in the run's org. Sabotage 257 restores that synthesis.
      foreign = "human:" <> Ash.UUID.generate()

      assert {:error, _} = Approvals.approve(approval.id, foreign)

      assert reload_target!(target.id).owner_id == nil,
             "a non-member executed a governed write in this org — the approver is unverified again"

      assert [%{state: :pending}] = pending_approvals(s.actor.org_id)
      assert reload_run!(run).state == :awaiting_approval

      # ...and the resolver itself refuses the foreign principal outright.
      assert {:error, :not_authorized} =
               Samen.Identity.ActiveMember.resolve(foreign, s.actor.org_id)
    end

    test "POSITIVE CONTROL: the SAME actor, once a real member of this org, executes (the refusal is the membership check, not breakage)" do
      {s, _run, target, approval, new_owner} = propose!()
      human = "human:" <> Ash.UUID.generate()

      assert {:error, _} = Approvals.approve(approval.id, human)
      assert reload_target!(target.id).owner_id == nil

      # The ONLY thing that changes is a real membership row in the run's org.
      Membership.register(human, s.actor.org_id, :member)

      assert {:ok, _decided, meta} = Approvals.approve(approval.id, human)
      assert meta.executed_by == "approver"
      assert reload_target!(target.id).owner_id == new_owner
    end

    test "RED: a membership in ANOTHER org is not a membership here" do
      {s, _run, target, approval, _new_owner} = propose!()
      human = "human:" <> Ash.UUID.generate()
      Membership.register(human, Ash.UUID.generate(), :owner)

      assert {:error, _} = Approvals.approve(approval.id, human)
      assert reload_target!(target.id).owner_id == nil

      Membership.register(human, s.actor.org_id, :member)
      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, human)
    end

    test "RED: an UNWIRED host refuses fail-closed (:approver_unresolvable) — never a synthesized member" do
      {s, _run, target, approval, _new_owner} = propose!()
      human = approver_id(approval.org_id)

      # Un-wire the seam entirely: the host has not told the kernel where memberships
      # live. The honest failure mode is "this write cannot be approved", never "the
      # write executed under an invented member".
      prior = Application.get_env(:samen_core, Samen.Identity.ActiveMember, [])
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, Keyword.delete(prior, :membership))

      try do
        assert Samen.Identity.ActiveMember.seam() == nil

        assert {:error, :approver_unresolvable} =
                 Samen.Identity.ActiveMember.resolve(human, s.actor.org_id)

        assert {:error, _} = Approvals.approve(approval.id, human)
        assert reload_target!(target.id).owner_id == nil
        assert [%{state: :pending}] = pending_approvals(s.actor.org_id)
      after
        Application.put_env(:samen_core, Samen.Identity.ActiveMember, prior)
      end

      # POSITIVE CONTROL: re-wired, the very same decision executes.
      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, human)
    end

    test "the approver's REAL role rides the execution and is recorded token-only — never a hardcoded :member" do
      for role <- [:owner, :admin, :member] do
        {_s, run, _target, approval, _new_owner} = propose!()
        human = approver_id(approval.org_id, role)

        assert {:ok, _decided, _meta} = Approvals.approve(approval.id, human)

        assert [turn] = turn_rows(run)
        assert turn.meta["approver_id"] == human

        assert turn.meta["approver_role"] == to_string(role),
               "the executing scope carried a hardcoded role instead of the approver's real one"
      end
    end

    test "an UNKNOWN role can only SUBTRACT authority: it normalizes to nil, never to :member" do
      org_id = Ash.UUID.generate()
      id = "human:" <> Ash.UUID.generate()
      Membership.register(id, org_id, :not_a_real_role)

      assert {:ok, scope} = Samen.Identity.ActiveMember.resolve(id, org_id)
      assert scope.actor.id == id
      assert scope.actor.org_id == org_id
      refute scope.actor.role == :member
      assert scope.actor.role == nil

      # ...and a blank/garbled principal never resolves at all.
      assert {:error, :not_authorized} = Samen.Identity.ActiveMember.resolve("", org_id)
      assert {:error, :not_authorized} = Samen.Identity.ActiveMember.resolve(nil, org_id)
      assert {:error, :not_authorized} = Samen.Identity.ActiveMember.resolve(id, nil)
    end

    # ── A6 FOLD F3 (the A5 verifier's R-A5-2) ───────────────────────────────────────
    test "RED: a seam answering {:ok, nil} — 'no membership found' — REFUSES, and nothing executes" do
      {s, run, target, approval, _new_owner} = propose!()

      prior = Application.get_env(:samen_core, Samen.Identity.ActiveMember, [])

      Application.put_env(
        :samen_core,
        Samen.Identity.ActiveMember,
        Keyword.put(prior, :membership, {A6NilSeam, :resolve})
      )

      human = "human:" <> Ash.UUID.generate()

      try do
        # `nil` IS an atom, so before A6 this matched the `{:ok, role} when is_atom(role)`
        # clause and produced a REAL scope with role nil — an ambiguous affirmative
        # admitted as a positive membership answer.
        assert A6NilSeam.resolve(human, s.actor.org_id) == {:ok, nil}

        assert {:error, :not_authorized} =
                 Samen.Identity.ActiveMember.resolve(human, s.actor.org_id)

        assert {:error, _} = Approvals.approve(approval.id, human)
        assert reload_target!(target.id).owner_id == nil
        assert [%{state: :pending}] = pending_approvals(s.actor.org_id)
        assert %{state: :awaiting_approval} = Ash.get!(Run, run.id, authorize?: false)
      after
        Application.put_env(:samen_core, Samen.Identity.ActiveMember, prior)
      end

      # POSITIVE CONTROL — the SAME seam shape with a real answer resolves and executes,
      # so the refusal above is the `nil`, not the `{m, f}` seam being broken.
      human2 = approver_id(s.actor.org_id, :member)
      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, human2)
      assert reload_target!(target.id).owner_id != nil
    end

    test "the nil-ROLE posture, pinned: identical where role is not consulted, NARROWER where it is" do
      # (a) On a target gated ONLY by `Samen.Policy.OrgScope` (org, not role), a nil-role
      # approver executes exactly as a :member one. That equivalence is INTENDED: the
      # resource asked nothing about role, so there is no role gate failing open.
      {s1, _run1, target1, approval1, new_owner1} = propose!()
      unknown = "human:" <> Ash.UUID.generate()
      Membership.register(unknown, s1.actor.org_id, :not_a_real_role)

      assert {:ok, scope} = Samen.Identity.ActiveMember.resolve(unknown, s1.actor.org_id)
      assert scope.actor.role == nil

      assert {:ok, _decided, _meta} = Approvals.approve(approval1.id, unknown)
      assert reload_target!(target1.id).owner_id == new_owner1

      # (b) CONTROL for the other half: `Samen.Scope.Role.rank/1` — the function every
      # role gate (`Samen.Policy.RoleAtLeast`) keys on — ranks nil BELOW :member, so on a
      # role-gated target the same approver is refused. (Proven end-to-end against a real
      # role-gated write target in driftwood's A6 vertical e2e, which has one.)
      assert Samen.Scope.Role.rank(nil) < Samen.Scope.Role.rank(:member)
      refute Samen.Scope.Role.at_least?(nil, :member)
      assert Samen.Scope.Role.at_least?(:member, :member)
    end
  end

  # ── A5 FOLD F2: ordinary concurrency does not escape the recursion guard ────────────

  describe "the recursion guard survives a spawn (the A4 verifier's R3)" do
    test "RED (sabotage 258's target): a tool that starts a nested agent run from inside Task.async is refused :depth_exceeded" do
      s = new_scope()

      with_spawn_probe(fn ->
        script([
          {:tool_call, "a5_spawn_probe", %{}},
          {:final, "declined to recurse from a task"}
        ])

        assert {:ok, %{run: run}} = run_scripted(SpawnAgent, s, "try to recurse via Task.async")

        assert [turn, _] = turn_rows(run)
        assert turn.tool_kind == "a5_spawn_probe"

        assert turn.error_kind == "depth_exceeded",
               "a Task.async escaped the ambient recursion marker — max_agent_depth never bound"

        # The decisive assertion: NO nested run row exists at all. A4 persisted the
        # child as a fresh TOP-LEVEL run (depth 0, chain []), so filtering on `depth > 0`
        # could not have seen it — count the definition's runs instead.
        assert [_only_parent] =
                 Run
                 |> Ash.Query.filter(org_id == ^s.actor.org_id)
                 |> Ash.read!(authorize?: false)
      end)
    end

    test "the marker is visible from inside the spawned process (the mechanism, not just the outcome)" do
      s = new_scope()

      with_spawn_probe(fn ->
        script([
          {:tool_call, "a5_spawn_probe", %{}},
          {:final, "observed"}
        ])

        assert {:ok, %{run: run}} = run_scripted(SpawnAgent, s, "observe from a task")

        assert %{depth: 0, chain: [chain_run_id]} = :persistent_term.get({:a5_probe, :seen})
        assert chain_run_id == run.id
      end)

      # POSITIVE CONTROL: a bare Task with no agent ancestry sees nothing.
      assert Task.async(fn -> Agent.current_provenance() end) |> Task.await() == nil
    end
  end

  describe "provenance from a pid on another node fails closed" do
    # A pid of a node this VM is not connected to, built from the external term format (no distribution needed).
    defp remote_pid do
      node = "fake_remote@nowhere"
      :erlang.binary_to_term(<<131, 88, 119, byte_size(node), node::binary, 7::32, 0::32, 1::32>>)
    end

    test "the fake remote pid really is remote (the test's own premise)" do
      pid = remote_pid()
      assert is_pid(pid)
      assert node(pid) != node()
    end

    test "RED: a remote ancestor is unknown provenance and counts as AT the ceiling, not as top level" do
      prior_callers = Process.get(:"$callers")
      Process.put(:"$callers", [remote_pid()])
      on_exit(fn -> if prior_callers, do: Process.put(:"$callers", prior_callers) end)

      assert %{depth: depth, chain: []} = Agent.current_provenance()
      assert depth == Agent.max_agent_depth()

      # and a run started under it is refused (it used to start at depth 0: the guard was reset)
      s = new_scope()
      script(final: "never reached")
      assert {:error, :depth_exceeded} = Agent.run(ReadOnly, s, "nested", provider: scripted_provider())
    end

    test "POSITIVE CONTROL: the same run with no remote ancestor is accepted" do
      s = new_scope()
      script(final: "ok")
      assert {:ok, _} = Agent.run(ReadOnly, s, "top level", provider: scripted_provider())
    end

    test "POSITIVE CONTROL: a local ancestor with no marker is still 'not inside a tool' (nil)" do
      parent = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(parent, :kill) end)

      assert Task.async(fn ->
               Process.put(:"$callers", [parent])
               Agent.current_provenance()
             end)
             |> Task.await() == nil
    end
  end

  # ── A5 FOLD F3: a lapsed proposal expires; it never executes ────────────────────────

  describe "parked-proposal deadline expiry (the A4 verifier's R4b)" do
    test "RED (sabotage 259's target): a LAPSED proposal is expired, its approval withdrawn, and it can never execute" do
      {s, run, target, approval, _new_owner} = propose!()

      # Lapse the deadline: the parked run's next_turn_at IS the approval deadline.
      lapse!(run)

      assert {:ok, expired} = Agent.expire_parked(run.id)
      assert expired.state == :expired
      assert expired.error_kind == "deadline_expired"

      assert expired.next_turn_at == nil,
             "a terminal run must clear the watchdog cursor exactly once (never-nil holds)"

      # The pending approval is WITHDRAWN — the lapsed proposal is no longer decidable.
      assert pending_approvals(s.actor.org_id) == []
      assert {:error, :not_pending} = Approvals.approve(approval.id, approver_id(approval.org_id))

      # ...and nothing was executed, at the seam either.
      assert reload_target!(target.id).owner_id == nil
      {:ok, turn_id} = WriteProposal.parse_subject_ref(approval.subject_ref)

      assert {:error, _} =
               Agent.execute_approved(turn_id, approval, %{actor: approver_id(approval.org_id)})

      assert reload_target!(target.id).owner_id == nil

      # The turn row is finalized honestly, token-only.
      assert [turn] = turn_rows(run)
      assert turn.status == :failed
      assert turn.error_kind == "deadline_expired"
      assert turn.meta["expired"] == true

      # One bounded transcript line records WHY, and the pending proposal is cleared.
      transcript = revealed_transcript(run)
      assert Enum.any?(transcript["lines"], &String.starts_with?(&1, "tool_expired:"))
      refute Map.has_key?(transcript, "pending")
    end

    test "POSITIVE CONTROL: a proposal whose deadline has NOT lapsed is untouched and still approvable" do
      {s, run, target, approval, new_owner} = propose!()

      # The sweep's selector is the deadline: a live proposal is not selected...
      assert due_expiry_ids() == []

      lapse!(run)
      assert run.id in due_expiry_ids(), "a lapsed parked run must be selectable by the sweep"

      # ...and un-lapsing it (a fresh deadline) removes it from the sweep again.
      arm!(run, DateTime.add(DateTime.utc_now(), 3600))
      assert due_expiry_ids() == []

      assert {:ok, _decided, _meta} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert reload_target!(target.id).owner_id == new_owner
      assert reload_run!(run).state == :running
      assert pending_approvals(s.actor.org_id) == []
    end

    test "RED: a run whose transcript was SHREDDED still has its approval withdrawn on expiry (it used to stay decidable)" do
      {s, run, target, approval, _new_owner} = propose!()
      lapse!(run)

      # The run subject is erased while the proposal is parked: the sealed transcript (which names the pending
      # approval) is no longer readable. `withdraw_pending_approval` used to read "unreadable" as "nothing pending".
      assert {:ok, %{attestation: %{state: :shredded}}} =
               Samen.Erasure.shred(run.id, repo: TestRepo, org_id: s.actor.org_id)

      assert [%{id: id}] = pending_approvals(s.actor.org_id)
      assert id == approval.id

      assert {:ok, expired} = Agent.expire_parked(run.id)
      assert expired.state == :expired

      # The approval was found through the proposed turn row and withdrawn: not decidable, nothing executed.
      assert pending_approvals(s.actor.org_id) == []
      assert {:error, :not_pending} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert reload_target!(target.id).owner_id == nil
    end

    test "withdrawal results: only a FAILED withdrawal is incomplete; already-terminal / absent / unwired are fine" do
      for ok <- [:ok, {:ok, :x}, {:error, :not_pending}, {:error, :not_found}, {:error, :no_approvals_module}] do
        refute Agent.__withdrawal_failed__?(ok)
      end

      for bad <- [{:error, :unavailable}, {:error, %RuntimeError{}}, :boom] do
        assert Agent.__withdrawal_failed__?(bad)
      end
    end

    test "expiry is idempotent and only ever applies to a PARKED run" do
      {_s, run, _target, _approval, _new_owner} = propose!()
      lapse!(run)

      assert {:ok, _expired} = Agent.expire_parked(run.id)
      assert {:error, :run_not_parked} = Agent.expire_parked(run.id)
      assert {:error, :not_found} = Agent.expire_parked(Ash.UUID.generate())
    end
  end

  describe "a lapsed proposal fails closed whether or not the expiry job could run" do
    # `Approvals.cancel` rides the approvals repo: with its connection down the withdrawal fails, so the expiry
    # rolls back and the run stays parked past its deadline.
    defp with_approvals_repo(repo) do
      prior = Application.get_env(:samen_core, Samen.Approvals)
      Application.put_env(:samen_core, Samen.Approvals, Keyword.put(prior, :repo, repo))
      on_exit(fn -> Application.put_env(:samen_core, Samen.Approvals, prior) end)
    end

    defp lapse_approval!(approval) do
      {:ok, id} = Ecto.UUID.dump(approval.id)

      Ecto.Adapters.SQL.query!(
        TestRepo,
        "UPDATE apv_approval SET apv_deadline_at = $1 WHERE apv_id = $2",
        [DateTime.add(DateTime.utc_now(), -60), id]
      )
    end

    test "RED: an approval past its deadline_at is refused at execution although the run was never expired" do
      {s, run, target, approval, _new_owner} = propose!()
      lapse_approval!(approval)

      # the run is still parked (the expiry job has not run); the lapsed approval must still not execute
      assert reload_run!(run).state == :awaiting_approval
      assert {:error, :proposal_expired} = Approvals.approve(approval.id, approver_id(approval.org_id))

      assert reload_target!(target.id).owner_id == nil
      assert [%{id: id}] = pending_approvals(s.actor.org_id)
      assert id == approval.id
      assert reload_run!(run).state == :awaiting_approval
    end

    test "withdrawal down: expire_parked is an {:error, :expiry_incomplete}, the run stays parked, and once the outage lifts it reaches :expired" do
      {s, run, target, approval, _new_owner} = propose!()
      lapse!(run)
      lapse_approval!(approval)

      Samen.FaultRepo.fail([:transaction])
      with_approvals_repo(Samen.FaultRepo)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :expiry_incomplete} = Agent.expire_parked(run.id)
          assert {:error, :expiry_incomplete} = Agent.expire_parked(run.id)
        end)

      # one value-free report per attempt (the cron re-enqueues every minute), never a stacktrace or a value
      assert length(Regex.scan(~r/write=agent_expire_parked/, log)) == 2
      refute log =~ "stacktrace"

      # fail-closed does not depend on the job: still parked, and the lapsed approval cannot execute
      assert reload_run!(run).state == :awaiting_approval
      Samen.FaultRepo.heal()
      assert {:error, :proposal_expired} = Approvals.approve(approval.id, approver_id(approval.org_id))
      assert reload_target!(target.id).owner_id == nil
      assert reload_run!(run).state == :awaiting_approval

      assert {:ok, %{state: :expired}} = Agent.expire_parked(run.id)
      assert pending_approvals(s.actor.org_id) == []
    end
  end

  # --- A5 helpers -------------------------------------------------------------------------

  # Drive the parked run's deadline (its `next_turn_at`) into the past — what the
  # `:agent_proposal_expiry` sweep selects on.
  defp lapse!(run), do: arm!(run, DateTime.add(DateTime.utc_now(), -60))

  defp arm!(run, at) do
    {:ok, pk} = Ecto.UUID.dump(run.id)

    Ecto.Adapters.SQL.query!(
      TestRepo,
      "UPDATE ai_agent_run SET arn_next_turn_at = $1 WHERE arn_id = $2",
      [at, pk]
    )

    :ok
  end

  # Exactly what the AshOban `:agent_proposal_expiry` trigger's `where` selects.
  defp due_expiry_ids do
    now = DateTime.utc_now()

    Run
    |> Ash.Query.filter(state == :awaiting_approval and not is_nil(next_turn_at))
    |> Ash.Query.filter(next_turn_at <= ^now)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.id)
  end

  # A host-extra READ tool whose run/2 does its work in a `Task.async` and tries to start
  # a nested agent run FROM THERE — the ordinary-concurrency hole R3 found.
  defp with_spawn_probe(fun) do
    previous = Application.get_env(:samen_core, Samen.Automation.Action, [])
    extra = Keyword.get(previous, :extra, %{})

    Application.put_env(
      :samen_core,
      Samen.Automation.Action,
      Keyword.put(previous, :extra, Map.put(extra, "a5_spawn_probe", A5SpawnProbe))
    )

    :persistent_term.erase({:a5_probe, :seen})

    try do
      fun.()
    after
      Application.put_env(:samen_core, Samen.Automation.Action, previous)
      :persistent_term.erase({:a5_probe, :seen})
    end
  end

  # --- the nesting probe seam ------------------------------------------------------------

  # A host-extra READ tool whose run/2 tries to start a nested agent run with NO depth
  # argument — registered through the sanctioned `extra:` seam only for the tests that
  # need it, and torn down after.
  defp with_probe_action(fun) do
    previous = Application.get_env(:samen_core, Samen.Automation.Action, [])
    extra = Keyword.get(previous, :extra, %{})

    Application.put_env(
      :samen_core,
      Samen.Automation.Action,
      Keyword.put(previous, :extra, Map.put(extra, "a4_nesting_probe", A4NestingProbe))
    )

    :persistent_term.erase({:a4_probe, :seen})

    try do
      fun.()
    after
      Application.put_env(:samen_core, Samen.Automation.Action, previous)
      :persistent_term.erase({:a4_probe, :seen})
    end
  end

end

defmodule A4NestingProbe do
  @moduledoc false
  @behaviour Samen.Automation.Action

  @tool_schema %{
    name: "a4_nesting_probe",
    description: "test-only probe that tries to start a nested agent run",
    params: []
  }

  @impl true
  def kind, do: :a4_nesting_probe

  @impl true
  def tool_schema, do: @tool_schema

  @impl true
  def effect, do: :read

  @impl true
  def validate(config, _resource_key) when is_map(config), do: {:ok, %{}}
  def validate(_config, _resource_key), do: {:error, :invalid_config}

  @impl true
  def run(_config, ctx) do
    # Record what the AMBIENT guard exposed while this tool executes...
    :persistent_term.put({:a4_probe, :seen}, Samen.AI.Agent.current_provenance())

    # ...then try to recurse with NO :depth option whatsoever.
    case Samen.AI.Agent.start(NestingAgent, ctx.actor, "nested goal") do
      {:error, kind} when is_atom(kind) -> {:error, kind}
      {:ok, _run} -> {:ok, %{kind: :a4_nesting_probe, recursed: true}}
      _ -> {:error, :tool_failed}
    end
  end
end

defmodule NestingAgent do
  @moduledoc false
  use Samen.AI.Agent,
    name: "a4.nesting",
    goal_prompt: "Try the probe. Reply FINAL: <answer> when done.",
    tools: ["a4_nesting_probe"]
end

defmodule A5SpawnProbe do
  @moduledoc false
  @behaviour Samen.Automation.Action

  @tool_schema %{
    name: "a5_spawn_probe",
    description: "test-only probe that tries to start a nested agent run from a spawned task",
    params: []
  }

  @impl true
  def kind, do: :a5_spawn_probe

  @impl true
  def tool_schema, do: @tool_schema

  @impl true
  def effect, do: :read

  @impl true
  def validate(config, _resource_key) when is_map(config), do: {:ok, %{}}

  @impl true
  def run(_config, ctx) do
    # The most ordinary way an action does concurrent work — and the exact escape the
    # A4 verifier found: the child process has an EMPTY process dictionary.
    Task.async(fn ->
      :persistent_term.put({:a5_probe, :seen}, Samen.AI.Agent.current_provenance())

      case Samen.AI.Agent.start(SpawnAgent, ctx.actor, "nested goal from a task") do
        {:error, kind} when is_atom(kind) -> {:error, kind}
        {:ok, _run} -> {:ok, %{kind: :a5_spawn_probe, recursed: true}}
        _ -> {:error, :tool_failed}
      end
    end)
    |> Task.await()
  end
end

defmodule SpawnAgent do
  @moduledoc false
  use Samen.AI.Agent,
    name: "a5.spawn",
    goal_prompt: "Try the probe. Reply FINAL: <answer> when done.",
    tools: ["a5_spawn_probe"]
end
