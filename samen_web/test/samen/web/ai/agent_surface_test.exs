defmodule Samen.Web.AI.AgentSurfaceTest do
  @moduledoc """
  ADR-047 A5 — the tenant + operator agent SURFACES.

  Tenant plane (`Samen.Web.AI.AgentLive`):

    * the run list + per-run detail render with JS off (ADR-042 Class B);
    * **org scope** — a run in another org does not exist for this surface (RP-AG-10:
      no row, no existence oracle);
    * **honesty copy driven by the persisted state**, never by a promoted last turn:
      `:budget_exhausted` says *this is not a partial answer*; `:expired` says the
      proposal lapsed and nothing executed; `:rejected` / `:failed` / `:cancelled` each
      render their own honest terminal (ADR-014 / ADR-047 §6);
    * the SIMULATED badge is driven by the turn row's persisted `simulated` flag
      (stamped at the chokepoint from `%Completion{}.simulated`), never parsed from text;
    * **cancel** goes through the kernel's org-scoped `Samen.AI.Agent.cancel/2` and says
      "stopping after the current step", never "stopped";
    * the **decision card** renders TOKEN-ONLY provenance (tool kind, turn index, arg key
      NAMES, args digest) and never an argument value, and the decide handler REFUSES an
      approval id that is not this run's pending proposal — re-read from the server on
      every click rather than trusted from the last render.

  Operator plane (`Samen.Web.Operator.AgentHealthLive` / `Samen.AI.Agent.Health`):

    * per-definition aggregates + the bounded run/turn log;
    * the **durable per-{org, definition} kill** is role-gated (readonly may view, never
      manage), narrowed to one tenant (the A2/A3 cross-tenant blast radius is closed),
      and only an explicit re-arm clears it.

  ## What is deliberately proven in samen_core instead

  The full click-to-EXECUTE path (a real `apv_approval` row, requester ≠ approver at the
  DB CHECK, the args-digest binding, approver-membership resolution, execution inside the
  decision transaction) is proven against the REAL engine in
  `samen_core/test/ai/agent_write_test.exs`; samen_web's scratch host wires no approvals
  engine by default (`agent_decide_kind_test.exs` wires one). This surface adds no second decision path —
  `AgentReads.decide/3` checks the approval's kind and passes through — so what is proven here is the surface's own contract: what it renders,
  and what it refuses to send to the engine.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.AI.Agent.Breaker
  alias Samen.AI.Agent.Health
  alias Samen.AI.Agent.Run
  alias Samen.OperatorPlane.Actor
  alias Samen.Web.AI.AgentLive
  alias Samen.Web.AI.AgentReads
  alias Samen.Web.Mount
  alias Samen.WebTest.AgentFixture

  setup do
    org_id = Ash.UUID.generate()
    on_exit(fn -> Breaker.reset() end)
    %{org_id: org_id}
  end

  defp tenant_mount,
    do: Mount.new(:ai, Samen.WebTest.Crm, Samen.WebTest.Repo, plane: Samen.Web.Plane.tenant())

  defp socket(mount) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, mount)
    |> Phoenix.Component.assign(:samen_acting_as, false)
  end

  defp render_list(org_id) do
    mount = tenant_mount()
    socket(mount) |> AgentLive.load(org_id) |> then(&render_html(AgentLive, &1.assigns))
  end

  defp render_detail(org_id, run_id) do
    mount = tenant_mount()

    socket(mount)
    |> AgentLive.load(org_id, run_id: run_id)
    |> then(&render_html(AgentLive, &1.assigns))
  end

  # ==========================================================================
  # The tenant surface
  # ==========================================================================

  test "the run LIST renders this org's runs with JS off", %{org_id: org_id} do
    run = AgentFixture.run!(org_id, agent: "support_triage", state: :running)

    html = render_list(org_id)
    assert html =~ "AI · Agent runs"
    assert html =~ "agent-run-#{run.id}"
    assert html =~ "support_triage"
  end

  test "ORG SCOPE: another org's run is not listed and its detail does not exist",
       %{org_id: org_id} do
    other_org = Ash.UUID.generate()
    foreign = AgentFixture.run!(other_org, agent: "foreign_agent", state: :running)
    mine = AgentFixture.run!(org_id, agent: "support_triage", state: :running)

    html = render_list(org_id)
    assert html =~ "agent-run-#{mine.id}"
    refute html =~ "agent-run-#{foreign.id}"
    refute html =~ "foreign_agent"

    # The detail read is the same conjunct: a foreign run does not exist (no oracle) —
    # the page falls back to the list rather than reporting "forbidden".
    assert {:error, :not_found} = AgentReads.get(tenant_mount(), org_id, foreign.id)
    detail_html = render_detail(org_id, foreign.id)
    refute detail_html =~ "agent-run-detail"

    # POSITIVE CONTROL: the same call for the OWN run resolves (the refusal is the scope).
    assert {:ok, _} = AgentReads.get(tenant_mount(), org_id, mine.id)
  end

  test "the DETAIL renders the bounded turn log and the SIMULATED badge from the persisted flag",
       %{org_id: org_id} do
    run = AgentFixture.run!(org_id, state: :running, current_turn: 1)
    _ = AgentFixture.turn!(run, %{simulated: true})

    html = render_detail(org_id, run.id)
    assert html =~ "agent-run-detail"
    assert html =~ "agent-turn-log"
    assert html =~ "fetch_record"
    assert html =~ "id, resource", "arg key NAMES are rendered"
    assert html =~ "SIMULATED — not a real model"

    # ...and a genuine (non-simulated) turn carries NO badge — the flag drives it.
    other = AgentFixture.run!(org_id, state: :running, current_turn: 1)
    _ = AgentFixture.turn!(other, %{simulated: false})
    refute render_detail(org_id, other.id) =~ "SIMULATED — not a real model"
  end

  test "BUDGET EXHAUSTION renders the honest copy — never a partial answer", %{org_id: org_id} do
    run =
      AgentFixture.run!(org_id,
        state: :budget_exhausted,
        error_kind: "max_turns",
        lines: ["I think the answer might be that the carrier was late"]
      )

    html = render_detail(org_id, run.id)
    assert html =~ ~s(data-state="budget_exhausted")
    assert html =~ "this is not a partial answer"
    assert html =~ "max_turns"
  end

  test "EXPIRED renders the honest lapsed-proposal copy (A5's F3 fold, surfaced)",
       %{org_id: org_id} do
    run = AgentFixture.run!(org_id, state: :expired, pending: %{"kind" => "assign_record_owner"})

    html = render_detail(org_id, run.id)
    assert html =~ ~s(data-state="expired")
    assert html =~ "deadline passed with no decision"
    assert html =~ "nothing was executed"
  end

  test "REJECTED / FAILED / CANCELLED each render their own honest terminal",
       %{org_id: org_id} do
    rejected = AgentFixture.run!(org_id, state: :rejected)
    failed = AgentFixture.run!(org_id, state: :failed, error_kind: "provider_error")
    cancelled = AgentFixture.run!(org_id, state: :cancelled)

    assert render_detail(org_id, rejected.id) =~ "A reviewer refused the proposed write"
    assert render_detail(org_id, failed.id) =~ "provider_error"
    assert render_detail(org_id, cancelled.id) =~ "Stopped at a turn boundary"
  end

  test "the run detail shows cached input as its own bucket, and only when there is some (issue #74)",
       %{org_id: org_id} do
    cached = AgentFixture.run!(org_id, state: :running)
    plain = AgentFixture.run!(org_id, state: :running)

    cached
    |> Ash.Changeset.for_update(:advance, %{
      input_tokens_used: 10,
      cached_input_tokens_used: 1500,
      output_tokens_used: 4
    })
    |> Ash.update!(authorize?: false)

    html = render_detail(org_id, cached.id)
    assert html =~ "tokens 10/4"
    assert html =~ "(+1500 cached)"

    # Positive control: a run that read nothing from the cache shows no cached figure.
    refute render_detail(org_id, plain.id) =~ "cached)"
  end

  test "CANCEL goes through the kernel's org-scoped cancel/2 and is honest about WHEN it stops",
       %{org_id: org_id} do
    run = AgentFixture.run!(org_id, state: :running)
    mount = tenant_mount()

    loaded = socket(mount) |> AgentLive.load(org_id, run_id: run.id)
    {:noreply, socket} = AgentLive.handle_event("cancel", %{"id" => run.id}, loaded)

    assert {:ok, "Stopping after the current step."} = socket.assigns.outcome

    reloaded = Ash.get!(Run, run.id, authorize?: false)
    assert reloaded.cancel_requested_at != nil, "the DURABLE flag is what a cancel sets"

    # RED: a foreign org's run cannot be cancelled from this org's surface.
    foreign = AgentFixture.run!(Ash.UUID.generate(), state: :running)

    {:noreply, refused} = AgentLive.handle_event("cancel", %{"id" => foreign.id}, loaded)

    assert {:error, _} = refused.assigns.outcome
    assert Ash.get!(Run, foreign.id, authorize?: false).cancel_requested_at == nil
  end

  # ==========================================================================
  # The decision card
  # ==========================================================================

  test "the DECISION CARD renders token-only provenance — never an argument value" do
    provenance = %{
      run_id: Ash.UUID.generate(),
      turn_index: 2,
      tool_kind: "assign_record_owner",
      arg_keys: ["id", "resource", "user_id"],
      args_digest: String.duplicate("ab", 32)
    }

    approval = %{id: Ash.UUID.generate(), deadline_at: ~U[2026-08-16 00:00:00Z]}

    run = %{
      id: provenance.run_id,
      state: :awaiting_approval,
      agent: "support_triage",
      current_turn: 2,
      max_turns: 8,
      tool_calls_used: 0,
      max_tool_calls: 12,
      input_tokens_used: 10,
      output_tokens_used: 4,
      error_kind: nil
    }

    assigns = %{
      samen_mount: tenant_mount(),
      samen_acting_as: false,
      actor_state: :ok,
      org_id: Ash.UUID.generate(),
      runs: [],
      run_id: run.id,
      outcome: nil,
      detail: %{
        run: run,
        goal: "who should own 4471?",
        lines: [],
        turns: [],
        approval: approval,
        provenance: provenance
      }
    }

    html = render_html(AgentLive, assigns)

    assert html =~ "agent-decision-card"
    assert html =~ "Awaiting your decision"
    assert html =~ "assign_record_owner"
    assert html =~ "id, resource, user_id", "arg key NAMES"
    assert html =~ provenance.args_digest
    assert html =~ "agent-approve"
    assert html =~ "agent-reject"

    # The honest framing: the write has NOT run, and cannot without a distinct human.
    assert html =~ "It has not run"
    assert html =~ "never argument values"

    # Nothing on the card is an argument VALUE — the approval row stores none (INV-1).
    refute html =~ "hilda@"
  end

  test "a decision click for an approval that is NOT this run's pending proposal is REFUSED before the engine",
       %{org_id: org_id} do
    # A parked run with no matching pending approval (samen_web mounts no approvals
    # engine, so `pending_approval/2` is nil) — a crafted phx-value must not be decided.
    run = AgentFixture.run!(org_id, state: :awaiting_approval)
    mount = tenant_mount()

    for action <- ["approve", "reject"] do
      loaded = socket(mount) |> AgentLive.load(org_id, run_id: run.id)
      {:noreply, socket} = AgentLive.handle_event(action, %{"id" => Ash.UUID.generate()}, loaded)

      assert {:error, msg} = socket.assigns.outcome
      assert msg =~ "no longer pending for this run"
    end

    # ...and the run is untouched: still parked, nothing decided, nothing executed.
    assert Ash.get!(Run, run.id, authorize?: false).state == :awaiting_approval
  end

  # ==========================================================================
  # The operator surface
  # ==========================================================================

  test "the operator SUMMARY rolls cached input up as its own figure, apart from tokens (issue #74)",
       %{org_id: org_id} do
    for {input, cached} <- [{10, 1_000}, {5, 250}] do
      AgentFixture.run!(org_id, agent: "support_triage", state: :succeeded)
      |> Ash.Changeset.for_update(:advance, %{
        input_tokens_used: input,
        cached_input_tokens_used: cached,
        output_tokens_used: 1
      })
      |> Ash.update!(authorize?: false)
    end

    {:ok, [support]} = Health.summary(Actor.new("op-1", :operator_admin), org_id)

    # `tokens` stays fresh input + output; cached input is reported beside it, not in it.
    assert support.tokens == 10 + 1 + 5 + 1
    assert support.cached_tokens == 1_250
  end

  test "the operator SUMMARY aggregates per definition and reports the durable kill state",
       %{org_id: org_id} do
    _ = AgentFixture.run!(org_id, agent: "support_triage", state: :succeeded)

    _ =
      AgentFixture.run!(org_id,
        agent: "support_triage",
        state: :failed,
        error_kind: "provider_error"
      )

    _ = AgentFixture.run!(org_id, agent: "billing_triage", state: :awaiting_approval)

    operator = Actor.new("op-1", :operator_admin)
    {:ok, summary} = Health.summary(operator, org_id)

    assert [billing, support] = Enum.sort_by(summary, & &1.agent)
    assert support.agent == "support_triage"
    assert support.total_runs == 2
    assert support.run_counts["succeeded"] == 1
    assert support.error_kind_counts["provider_error"] == 1
    refute support.killed

    assert billing.awaiting_approval == 1

    # The durable kill lands on ONE {org, definition} and shows up as state.
    assert :ok = Health.kill(operator, org_id, "support_triage")
    {:ok, summary} = Health.summary(operator, org_id)
    assert Enum.find(summary, &(&1.agent == "support_triage")).killed
    assert Enum.find(summary, &(&1.agent == "support_triage")).kill_reason == "operator"
    refute Enum.find(summary, &(&1.agent == "billing_triage")).killed

    # ...and only an explicit re-arm clears it (trips never self-heal).
    assert Breaker.definition_killed?(org_id, "support_triage")
    assert :ok = Health.rearm(operator, org_id, "support_triage")
    refute Breaker.definition_killed?(org_id, "support_triage")
  end

  test "RED: a READONLY operator may VIEW but never kill or re-arm", %{org_id: org_id} do
    _ = AgentFixture.run!(org_id, agent: "support_triage", state: :running)
    readonly = Actor.new("op-2", :operator_readonly)

    assert {:ok, _} = Health.summary(readonly, org_id)
    assert {:ok, _} = Health.runs(readonly, org_id)
    assert {:error, :not_authorized} = Health.kill(readonly, org_id, "support_triage")
    assert {:error, :not_authorized} = Health.rearm(readonly, org_id, "support_triage")
    refute Breaker.definition_killed?(org_id, "support_triage")

    # ...and a non-operator actor cannot even view.
    assert {:error, :not_authorized} = Health.summary(%{id: "nobody"}, org_id)

    # POSITIVE CONTROL: an operator_admin can (the refusal is the role, not breakage).
    assert :ok = Health.kill(Actor.new("op-1", :operator_admin), org_id, "support_triage")
  end

  test "the operator health page renders per-definition rows + the kill affordance",
       %{org_id: org_id} do
    _ = AgentFixture.run!(org_id, agent: "support_triage", state: :running)
    operator = Actor.new("op-1", :operator_admin)
    {:ok, summary} = Health.summary(operator, org_id)
    {:ok, runs} = Health.runs(operator, org_id)

    html = render_health(org_id, summary: summary, runs: runs, operator: operator)
    assert html =~ "Agent health"
    assert html =~ "agent-support_triage"
    assert html =~ "kill-support_triage"
    assert html =~ "no transcript"
  end

  # ==========================================================================
  # A6 FOLD F2 (the A5 verifier's R-A5-4) — "nothing to show" vs "cannot read"
  # ==========================================================================

  describe "the operator agent-health surface is fail-HONEST about an unwired host" do
    test "AVAILABILITY: a wired host is :available; an UNWIRED one is :unavailable, and the reads REFUSE",
         %{org_id: org_id} do
      operator = Actor.new("op-1", :operator_admin)
      _ = AgentFixture.run!(org_id, agent: "support_triage", state: :running)

      # WIRED (this host is): the reads answer, and an empty org is honestly empty.
      assert Health.availability() == :available
      assert Health.available?()
      assert {:ok, [_]} = Health.runs(operator, org_id)
      assert {:ok, []} = Health.runs(operator, Ash.UUID.generate())

      # UNWIRED: the seam names no reachable repo — the pawchart/demo posture exactly.
      unwire(fn ->
        assert Health.availability() == :unavailable

        assert {:error, :unavailable} = Health.summary(operator, org_id)
        assert {:error, :unavailable} = Health.runs(operator, org_id)
        assert {:error, :unavailable} = Health.turns(operator, org_id, Ash.UUID.generate())

        # AUTHZ still refuses FIRST — an unauthorized caller learns nothing about wiring.
        assert {:error, :not_authorized} = Health.summary(%{id: "nobody"}, org_id)
      end)

      # POSITIVE CONTROL — re-wired, the identical calls answer again.
      assert {:ok, [_]} = Health.runs(operator, org_id)
    end

    test "the page renders an EXPLICIT 'not wired' state — never the empty-success claim",
         %{org_id: org_id} do
      html = render_health(org_id, agent_plane: :unavailable)

      assert html =~ "agent-plane-unavailable"
      assert html =~ "Agent plane not wired on this host"
      assert html =~ ":samen_ai_agent_run_repo"

      refute html =~ "No agent runs for this org.",
             "an unreadable surface claimed it read nothing — the fail-honest contract inverted"

      # ANTI-TAUTOLOGY: a WIRED host with genuinely no runs still renders the empty state,
      # so the assertion above discriminates cannot-read from honestly-empty.
      empty = render_health(org_id, agent_plane: :available)
      assert empty =~ "No agent runs for this org."
      refute empty =~ "agent-plane-unavailable"
    end

    test "RED: a run / turn log whose READ failed renders the kit error state + retry, never 'No runs recorded.'; an honest empty still does (control)",
         %{org_id: org_id} do
      # POSITIVE CONTROL: honestly empty
      empty = render_health(org_id, selected_run: "run-1")
      assert empty =~ "No agent runs for this org."
      assert empty =~ "No runs recorded."
      assert empty =~ "No turns for that run."
      refute empty =~ "agent-read-error"

      failed = render_health(org_id, selected_run: "run-1", read_errors: [:summary, :runs, :turns])

      for class <- ["agent-read-error", "agent-run-read-error", "turn-read-error"] do
        assert failed =~ class
      end

      assert failed =~ ~s(phx-click="retry_load")
      refute failed =~ "No agent runs for this org."
      refute failed =~ "No runs recorded."
      refute failed =~ "No turns for that run."
    end

    test "RED: load/3 maps a failed turn read to a read error (the turn table is unreadable), a readable one to none (control)",
         %{org_id: org_id} do
      run = AgentFixture.run!(org_id, agent: "support_triage", state: :running)
      operator_id = Ash.UUID.generate()
      open_impersonation!(operator_id, org_id)

      load = fn ->
        %Phoenix.LiveView.Socket{}
        |> Phoenix.Component.assign(:samen_mount, build_operator_mount(operator_id))
        |> Phoenix.Component.assign(:samen_acting_as, false)
        |> with_operator_identity(operator_id)
        |> Samen.Web.Operator.AgentHealthLive.load(org_id, selected_run: to_string(run.id))
      end

      # POSITIVE CONTROL
      assert load.().assigns.read_errors == []

      Samen.WebTest.Repo.query!("ALTER TABLE ai_agent_turn RENAME TO ai_agent_turn_unreadable")

      ExUnit.CaptureLog.capture_log(fn ->
        socket = load.()
        assert socket.assigns.impersonation == :active
        assert :turns in socket.assigns.read_errors
        assert render_html(Samen.Web.Operator.AgentHealthLive, socket.assigns) =~ "turn-read-error"
      end)
    end

    test "RED: a crafted NON-UUID select_run id is 'no such run' (no read error), not an outage; a well-formed run id whose turn read fails still is one (control)",
         %{org_id: org_id} do
      run = AgentFixture.run!(org_id, agent: "support_triage", state: :running)
      operator_id = Ash.UUID.generate()
      open_impersonation!(operator_id, org_id)

      load = fn selected ->
        %Phoenix.LiveView.Socket{}
        |> Phoenix.Component.assign(:samen_mount, build_operator_mount(operator_id))
        |> Phoenix.Component.assign(:samen_acting_as, false)
        |> with_operator_identity(operator_id)
        |> Samen.Web.Operator.AgentHealthLive.load(org_id, selected_run: selected)
      end

      Samen.WebTest.Repo.query!("ALTER TABLE ai_agent_turn RENAME TO ai_agent_turn_unreadable")

      ExUnit.CaptureLog.capture_log(fn ->
        # POSITIVE CONTROL: the turn table is unreadable, so a well-formed id IS an outage
        assert :turns in load.(to_string(run.id)).assigns.read_errors

        for crafted <- ["not-a-uuid", "../../etc", "samen:run:garbled"] do
          socket = load.(crafted)
          assert socket.assigns.impersonation == :active
          refute :turns in socket.assigns.read_errors, "#{crafted}: a malformed run id rendered as an outage"
          assert socket.assigns.turns == []
        end
      end)
    end

    test "an UNREADABLE kill row renders 'kill state unreadable', never 'active'", %{
      org_id: org_id
    } do
      operator = Actor.new("op-1", :operator_admin)
      _ = AgentFixture.run!(org_id, agent: "support_triage", state: :running)

      {:ok, summary} = Health.summary(operator, org_id)
      assert [%{kill_state: :active, killed: false}] = summary
      assert render_health(org_id, summary: summary) =~ "active"

      # THE DECISION ITSELF (the shipped tri-state the summary rows carry). `Breaker.
      # definition_killed?/2` fails CLOSED on an unreadable kill table — every run of the
      # definition is being refused — so reporting `active` there is the DISPLAY
      # contradicting the engine. `:unknown` is the honest third state.
      assert Health.kill_state(false, nil) == :unknown
      assert Health.kill_state(false, %{killed_at: nil, rearmed_at: nil}) == :unknown

      # ...paired with its positive controls on the READABLE side (anti-tautology: the
      # variable under test is readability, not the row).
      assert Health.kill_state(true, nil) == :active
      killed_row = %{killed_at: DateTime.utc_now(), rearmed_at: nil}
      assert Health.kill_state(true, killed_row) == :killed

      unknown = Enum.map(summary, &Map.put(&1, :kill_state, Health.kill_state(false, nil)))
      html = render_health(org_id, summary: unknown)

      assert html =~ "kill state unreadable"
      assert html =~ "kill-unknown-support_triage"
      refute html =~ ~s(id="kill-support_triage"), "a kill affordance on unreadable kill state"
    end

    test "kills_status/1 distinguishes readable-empty from unreadable", %{org_id: org_id} do
      assert {:ok, []} = Breaker.kills_status(org_id)
      assert :ok = Breaker.kill_definition(org_id, "support_triage", :operator)
      assert {:ok, [_]} = Breaker.kills_status(org_id)

      # A non-binary org id cannot be read at all — refused, never an empty success.
      assert {:error, :unavailable} = Breaker.kills_status(nil)
      assert Breaker.kills(nil) == []
    end
  end

  # Point the agent-plane repo seam at a module that is not a running repo — the exact
  # shape of a host that mounted `samen_operator_routes/2` and wired no agent tables.
  defp unwire(fun) do
    prior = Application.get_env(:samen_core, :samen_ai_agent_run_repo)
    Application.put_env(:samen_core, :samen_ai_agent_run_repo, Samen.WebTest.NoSuchRepo)

    try do
      fun.()
    after
      Application.put_env(:samen_core, :samen_ai_agent_run_repo, prior)
    end
  end

  defp render_health(org_id, opts) do
    assigns =
      %{
        samen_mount: build_operator_mount(Ash.UUID.generate()),
        no_org: false,
        impersonation: :active,
        target_org_id: org_id,
        operator: Keyword.get(opts, :operator, Actor.new("op-1", :operator_admin)),
        agent_plane: Keyword.get(opts, :agent_plane, :available),
        summary: Keyword.get(opts, :summary, []),
        runs: Keyword.get(opts, :runs, []),
        turns: Keyword.get(opts, :turns, []),
        costs: Keyword.get(opts, :costs, {:error, :not_recorded}),
        read_errors: Keyword.get(opts, :read_errors, []),
        selected_run: Keyword.get(opts, :selected_run),
        action_error: nil,
        session_info: nil,
        open_error: nil
      }

    render_html(Samen.Web.Operator.AgentHealthLive, assigns)
  end

  # ==========================================================================
  # A5 FOLD F1 — the approver-membership seam, on a REAL Identity mount
  # ==========================================================================

  describe "Samen.Identity.ActiveMember over a real materialized Membership resource" do
    alias Samen.Identity.ActiveMember
    alias Samen.Scopes.Identity.Membership
    alias Samen.Scopes.Identity.User

    test "resolves a REAL member with their REAL role, and refuses everyone else",
         %{org_id: org_id} do
      # The host seam here is the genuine `use Samen.Scopes.Identity` Membership resource
      # (config :samen_core, Samen.Identity.ActiveMember, membership: …), so this exercises
      # the Ash-RESOURCE path of the fold rather than a fixture.
      assert ActiveMember.seam() == Membership

      {owner, _} = seed_member!(org_id, :owner)
      {member, _} = seed_member!(org_id, :member)

      assert {:ok, owner_scope} = ActiveMember.resolve(owner.id, org_id)
      assert owner_scope.actor.id == owner.id
      assert owner_scope.actor.org_id == org_id

      assert owner_scope.actor.role == :owner,
             "the approver's REAL role must ride the scope — A4 hardcoded :member here"

      assert {:ok, member_scope} = ActiveMember.resolve(member.id, org_id)
      assert member_scope.actor.role == :member
      assert member_scope.actor.membership_id != nil

      # RED: a wholly foreign actor id is refused — no membership row, no authority.
      assert {:error, :not_authorized} = ActiveMember.resolve(Ash.UUID.generate(), org_id)

      # RED: a real member of ANOTHER org is not a member here.
      other_org = Ash.UUID.generate()
      {elsewhere, _} = seed_member!(other_org, :owner)
      assert {:error, :not_authorized} = ActiveMember.resolve(elsewhere.id, org_id)
      # ...positive control: they DO resolve in their own org.
      assert {:ok, _} = ActiveMember.resolve(elsewhere.id, other_org)
    end

    test "RED: a SUSPENDED member is not an approver (no authority); CONTROL: reactivated, they resolve again",
         %{org_id: org_id} do
      {admin, membership} = seed_member!(org_id, :admin)
      assert {:ok, %{actor: %{role: :admin}}} = ActiveMember.resolve(admin.id, org_id)

      set_status = fn status ->
        Membership
        |> Ash.get!(membership.id, authorize?: false)
        |> Ash.Changeset.for_update(:update, %{status: status}, authorize?: false)
        |> Ash.update!()
      end

      set_status.("suspended")
      assert {:error, :not_authorized} = ActiveMember.resolve(admin.id, org_id)

      set_status.("active")
      assert {:ok, %{actor: %{role: :admin}}} = ActiveMember.resolve(admin.id, org_id)
    end

    test "an UNWIRED host is fail-closed — never a synthesized member", %{org_id: org_id} do
      {member, _} = seed_member!(org_id, :member)
      prior = Application.get_env(:samen_core, Samen.Identity.ActiveMember, [])

      Application.put_env(
        :samen_core,
        Samen.Identity.ActiveMember,
        Keyword.delete(prior, :membership)
      )

      try do
        assert ActiveMember.seam() == nil
        assert {:error, :approver_unresolvable} = ActiveMember.resolve(member.id, org_id)
      after
        Application.put_env(:samen_core, Samen.Identity.ActiveMember, prior)
      end

      assert {:ok, _} = ActiveMember.resolve(member.id, org_id)
    end

    defp seed_member!(org_id, role) do
      user =
        User
        |> Ash.Changeset.for_create(:create, %{
          org_id: org_id,
          handle: "u-#{System.unique_integer([:positive])}"
        })
        |> Ash.create!(authorize?: false)

      membership =
        Membership
        |> Ash.Changeset.for_create(:create, %{org_id: org_id, user_id: user.id, role: role})
        |> Ash.create!(authorize?: false)

      {user, membership}
    end
  end
end
