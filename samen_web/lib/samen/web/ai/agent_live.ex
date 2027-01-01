defmodule Samen.Web.AI.AgentLive do
  @moduledoc """
  Surface 6/6 of the tenant-plane AI UI kit — the AGENT RUN surface (ADR-047 §8/A5):
  the run list, the per-run detail (progress, bounded turn log, transcript), the CANCEL
  affordance, and the APPROVE/REJECT decision card for a run parked
  `:awaiting_approval`.

  ## The decision card drives the REAL approvals machinery

  Before A5 an agent write proposal could only be decided through the
  `Samen.Approvals.approve/3` API. This surface renders the card; it does **not** add a
  decision path. `Samen.Web.AI.AgentReads.decide/3` is a thin pass-through to the engine,
  so every guarantee A4 shipped still binds, unchanged and unweakened:

    * requester ≠ approver, at BOTH the policy layer and the `<abbrev>_distinct_party`
      DB CHECK — the AI service principal that requested it can never decide it;
    * the args-digest binding: the approval of proposal X executes exactly X;
    * `verify_approval/4`'s DB-state guard: only a genuinely `:approved` row executes;
    * (A5) the approver is resolved to a REAL member of the run's org with their REAL
      role — a non-member's click refuses and NOTHING executes.

  The acting principal is the AUTHENTICATED PRINCIPAL from the signed session, never a
  form field, and the approval id is validated against THIS run's own `:proposed` turn
  row before the card renders it — so a crafted `phx-value-approval` for another run's
  proposal cannot be decided here.

  ## The approver is a PERSON, not the org (A6 — the A5 verifier's R-A5-3)

  A5 took the acting principal from `Mount.scope(mount, org_id)`, whose tenant-plane actor
  id is the SYNTHETIC per-org broker pseudo-principal `"broker:<org_id>"` — identical for
  every human in the org and never the logged-in user. On a wired host that fail-CLOSED
  (no membership row exists for `broker:<org>`), which was the right direction but left the
  card non-functional; and had any host ever created that membership, an agent write would
  have been attributable to an ORG rather than to a PERSON — the E3 distinct-party CHECK
  still holds (the requester is the AI principal), but the consent record loses its human.

  A6 threads the principal `Samen.Web.TenantAuthz` pins into the socket
  (`:samen_tenant_principal`, resolved through `Samen.Web.CurrentOrg.principal_id/2` — the
  spine credential id, else the legacy BYO session id), falling back to the same value
  stashed on the mount labels by `Samen.Web.Live.assign_mount/2`. It is FAIL-CLOSED: no
  authenticated principal ⇒ no decision is attempted at all, and `Samen.Identity.ActiveMember`
  then verifies that principal really holds a membership row in the run's org. So the
  `decided_by` on the approval, the executing actor, and the audit all name the real human
  who clicked. Sabotage 263.

  ## What the card shows: token-only provenance

  `Samen.AI.Agent.WriteProposal.provenance/1` — run id, turn index, tool kind, arg key
  NAMES, and the sha256 args digest. It is structurally incapable of carrying an arg
  VALUE (ADR-040 §4.4 / INV-1: the approval row stores no inputs). The values a reviewer
  would want live only inside the run's vault-routed transcript, which is exactly what
  the transcript panel below renders — on the actor's plane.

  ## Masking (the MaskingCase three-proofs, ADR-047 §7.3)

  The transcript is the run's ONE vault-routed field. It is resolved by
  `Samen.Api.PiiResolution` in `AgentReads.get/3` — this module NEVER hand-masks and
  never branches on plane (ADR-042). Tenant plane renders clear; operator-without-grant
  renders `••••` with no `vt_*` token in the DOM. Three proofs ship in
  `samen_web/test/samen/web/agent_masking_test.exs`; sabotage 261 makes them refutable.

  ## Honesty (ADR-014 / ADR-047 §6)

  A terminal run renders its state VERBATIM from the row: `:budget_exhausted` says the
  run stopped at a budget and that this is **not a partial answer** — the last assistant
  line is never promoted to an answer here either. `:expired` says the proposal's
  deadline lapsed and nothing executed. The SIMULATED badge is driven by the turn row's
  persisted `simulated` flag (stamped from `%Completion{}.simulated` at the chokepoint),
  never parsed from text.

  ADR-042 Class B: the list, the detail, the turn log and the transcript all render from
  `mount`/`load` with no socket; cancel/approve/reject are `phx-click` writes.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Live, only: [assign_mount: 2]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, name: 2]
  import Samen.Web.AI.Components
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.AI.AgentReads
  alias Samen.Web.{LoadOnce, Mount, TenantActor}

  # A run at work changes by the second; one that waits for a person may do so for days.
  @at_work_ms 3_000
  @waiting_ms 15_000

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    mount = socket.assigns[:samen_mount]
    org_id = Samen.Web.CurrentOrg.resolve(mount, params, session)
    {:ok, LoadOnce.mounted(socket, session, {org_id, params["id"]}, &load(&1, org_id, run_id: params["id"]))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    org_id = socket.assigns[:org_id]
    {:noreply, LoadOnce.params(socket, {org_id, params["id"]}, &load(&1, org_id, run_id: params["id"]))}
  end

  @doc "The framework page-load seam (also the test entry point — no socket required)."
  def load(socket, org_id, opts \\ []) do
    # Agent runs are read from the member role up (`Samen.AI.Agent.Run`): a refused person is a state of the page, nothing is read.
    case access(socket, org_id) do
      :ok -> socket |> Phoenix.Component.assign(:actor_state, :ok) |> load_for(org_id, opts)
      refused -> load_refused(socket, org_id, refused, opts)
    end
  end

  # Who acts, asked on every load and before every decision; with no organisation there is nothing to gate.
  defp access(_socket, nil), do: :ok

  defp access(socket, org_id) do
    case TenantActor.socket_scope_from(socket, org_id, :member) do
      {:ok, _scope} -> :ok
      {:error, :unavailable} -> :unavailable
      refused -> refused
    end
  end

  defp load_refused(socket, org_id, state, opts) do
    Phoenix.Component.assign(socket,
      actor_state: state,
      org_id: org_id,
      runs: [],
      runs_error: false,
      detail_error: false,
      run_id: Keyword.get(opts, :run_id),
      detail: nil,
      outcome: nil
    )
  end

  defp load_for(socket, org_id, opts) do
    mount = socket.assigns[:samen_mount]
    run_id = Keyword.get(opts, :run_id)

    # A FAILED read is the error state (retry), never "No agent runs yet" / a silently absent run.
    {detail, detail_error} =
      case run_id && org_id && AgentReads.get_result(mount, org_id, run_id) do
        {:ok, detail} -> {detail, false}
        {:error, :unavailable} -> {nil, true}
        _ -> {nil, false}
      end

    runs_result = if(org_id, do: AgentReads.list_result(mount, org_id), else: {:ok, []})

    socket
    |> Phoenix.Component.assign(:org_id, org_id)
    |> Phoenix.Component.assign(:runs, Samen.Web.Reads.Guard.value(runs_result, []))
    |> Phoenix.Component.assign(:runs_error, Samen.Web.Reads.Guard.unavailable?(runs_result))
    |> Phoenix.Component.assign(:detail_error, detail_error)
    |> Phoenix.Component.assign(:run_id, run_id)
    |> Phoenix.Component.assign(:detail, detail)
    |> Phoenix.Component.assign(:outcome, Keyword.get(opts, :outcome, nil))
    |> schedule_refresh()
  end

  # While a run goes on, the open page looks again on its own. One timer at a time; the first, dead render has nobody to send a message to.
  defp schedule_refresh(socket) do
    if ref = socket.assigns[:refresh_timer], do: Process.cancel_timer(ref)
    wait = socket.assigns |> shown_states() |> wait_ms()
    Phoenix.Component.assign(socket, :refresh_timer, if(wait != nil and connected?(socket), do: Process.send_after(self(), :refresh, wait)))
  end

  defp shown_states(%{detail: %{run: run}}), do: [run.state]
  defp shown_states(%{run_id: nil, runs: runs}), do: Enum.map(runs, & &1.state)
  defp shown_states(_assigns), do: []

  defp wait_ms(states) do
    cond do
      Enum.any?(states, &(&1 in [:queued, :running])) -> @at_work_ms
      :awaiting_approval in states -> @waiting_ms
      true -> nil
    end
  end

  # A message of the page's own timer. It loads like a navigation does, so who acts is asked again; what was said about a click stays.
  @impl true
  def handle_info(:refresh, socket) do
    %{org_id: org_id, run_id: run_id, outcome: outcome} = socket.assigns
    {:noreply, load(socket, org_id, run_id: run_id, outcome: outcome)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_event(event, _params, socket) when event in ["retry_load", "retry_actor"],
    do: {:noreply, load(socket, socket.assigns[:org_id], run_id: socket.assigns[:run_id])}

  # A write asks again who acts: the role may have changed since the page was loaded.
  def handle_event(event, params, socket) do
    if access(socket, socket.assigns[:org_id]) == :ok,
      do: act(event, params, socket),
      else: {:noreply, load(socket, socket.assigns[:org_id], run_id: socket.assigns[:run_id])}
  end

  defp act("cancel", %{"id" => run_id}, socket) do
    outcome =
      case AgentReads.cancel(socket.assigns[:samen_mount], socket.assigns[:org_id], run_id) do
        {:ok, _run} -> {:ok, gettext("Stopping after the current step.")}
        {:error, :already_terminal} -> {:info, gettext("That run has already finished.")}
        {:error, :unavailable} -> {:error, gettext("That run could not be cancelled right now. Try again.")}
        {:error, _} -> {:error, gettext("That run could not be cancelled.")}
      end

    {:noreply, load(socket, socket.assigns[:org_id], run_id: socket.assigns[:run_id], outcome: outcome)}
  end

  defp act("approve", %{"id" => approval_id}, socket), do: decide(socket, :approve, approval_id)
  defp act("reject", %{"id" => approval_id}, socket), do: decide(socket, :reject, approval_id)

  # The WRITE gate, re-consulted on every decision click and never trusted from the last
  # render: the approval id must be THE pending approval of THE run this page is showing,
  # re-read from the server. A crafted phx-value for another run's (or another org's)
  # proposal finds no match and is refused without ever reaching the engine.
  defp decide(socket, action, approval_id) do
    mount = socket.assigns[:samen_mount]
    org_id = socket.assigns[:org_id]
    run_id = socket.assigns[:run_id]

    outcome =
      with {:ok, detail} <- fetch_detail(mount, org_id, run_id),
           %{id: ^approval_id} <- detail.approval,
           # TAGGED so a nil principal can never be confused with a nil approval above —
           # the two refusals are different facts and must not share a clause.
           {:principal, actor_id} when is_binary(actor_id) <- {:principal, principal_id(socket)} do
        classify(action, AgentReads.decide(action, approval_id, actor_id))
      else
        # An unauthenticated session is refused HERE, before the engine — and told which
        # rule refused it. `nil` is never handed on as an actor (A6/R-A5-3 fail-closed).
        {:principal, _} ->
          {:error, gettext("You must be signed in as a member of this org to decide a proposal.")}

        _ ->
          {:error, gettext("That proposal is no longer pending for this run.")}
      end

    {:noreply, load(socket, org_id, run_id: run_id, outcome: outcome)}
  end

  defp fetch_detail(_mount, nil, _run_id), do: :error
  defp fetch_detail(_mount, _org_id, nil), do: :error
  defp fetch_detail(mount, org_id, run_id), do: AgentReads.get(mount, org_id, run_id)

  # THE acting principal (A6 / R-A5-3): the AUTHENTICATED human, never the synthetic
  # per-org `broker:<org_id>` pseudo-principal `Mount.scope/2` fabricates for the tenant
  # plane. `:samen_tenant_principal` is pinned by `Samen.Web.TenantAuthz`'s `on_mount`
  # (from the SIGNED session only — never a param); the mount-label copy is the same
  # value, stashed by `Samen.Web.Live.assign_mount/2` for the helpers that see no socket.
  # Nil ⇒ refuse: an unauthenticated caller has no identity to record a consent against.
  defp principal_id(socket) do
    case socket.assigns[:samen_tenant_principal] do
      id when is_binary(id) and id != "" -> id
      _ -> stashed_principal(socket.assigns[:samen_mount])
    end
  end

  defp stashed_principal(%Mount{} = mount) do
    case Mount.label(mount, Samen.Web.TenantRole.principal_label(), nil) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp stashed_principal(_mount), do: nil

  # Every refusal is reported HONESTLY and specifically — an approver who was refused
  # must never see "approved" (ADR-014), and must be told which rule refused them.
  defp classify(:approve, {:ok, _}), do: {:ok, gettext("Approved — the write executed as you, inside the decision.")}
  defp classify(:reject, {:ok, _}), do: {:ok, gettext("Rejected — the run stopped and nothing was executed.")}
  defp classify(_action, {:error, :self_approval}), do: {:error, gettext("The requester of a proposal can never approve it.")}
  defp classify(_action, {:error, :not_authorized}), do: {:error, gettext("You are not a member of this org, so you cannot decide this proposal.")}
  defp classify(_action, {:error, :approver_unresolvable}), do: {:error, gettext("Approvals are not wired on this host — nothing was executed.")}
  defp classify(_action, {:error, :not_pending}), do: {:error, gettext("That proposal has already been decided.")}
  defp classify(_action, {:error, {:tool_failed, kind}}), do: {:error, gettext("The approved write failed (%{kind}) — the decision was rolled back and the proposal is still pending.", kind: kind)}
  defp classify(_action, {:error, :proposal_mismatch}), do: {:error, gettext("The proposal no longer matches what was approved — nothing was executed.")}
  defp classify(_action, {:error, _}), do: {:error, gettext("That decision could not be completed — nothing was executed.")}

  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell>
      <:sidebar>
        <.sidebar title={name(@samen_mount, @org_id)} subtitle={gettext("AI")} logo={Mount.label(@samen_mount, :glyph, gettext("AI"))}>
          <.ai_sidebar_nav active={:agents} base={ai_base(@samen_mount)} />
          <:footer>
            <.account_footer mount={@samen_mount} org_id={@org_id} initials={gettext("AI")} />
          </:footer>
        </.sidebar>
      </:sidebar>

      <.topbar title={gettext("AI · Agent runs")} crumbs={[gettext("AI"), gettext("Agent runs")]} />
      <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />
      <.ai_tabs active={:agents} base={ai_base(@samen_mount)} />

      <%= if is_nil(@org_id) do %>
        <.no_org_card mount={@samen_mount} />
      <% end %>
      <.actor_refused :if={@org_id && @actor_state != :ok} state={@actor_state} title={gettext("Agent runs")} nothing={gettext("there are no agent runs to show")} />
      <%= if @org_id && @actor_state == :ok do %>
        <div class="pane" id="ai-agents" style="display:flex;flex-direction:column;gap:16px;padding:16px">
          <.outcome_card :if={@outcome} outcome={@outcome} />

          <%= cond do %>
            <% @detail -> %>
              <.run_detail detail={@detail} base={ai_base(@samen_mount)} />
            <% @detail_error -> %>
              <.error_state class="agent-detail-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
            <% true -> %>
              <.run_list runs={@runs} runs_error={@runs_error} base={ai_base(@samen_mount)} />
          <% end %>
        </div>
      <% end %>
    </.app_shell>
    """
  end

  attr :outcome, :any, required: true

  defp outcome_card(assigns) do
    {kind, msg} = assigns.outcome
    assigns = assigns |> assign(:kind, kind) |> assign(:msg, msg)

    ~H"""
    <div class="card" id="agent-outcome" data-state={@kind} style="padding:12px">
      <.pill variant={outcome_variant(@kind)}>{outcome_label(@kind)}</.pill>
      <span id="agent-outcome-msg" style="margin-left:8px;color:var(--muted);font-size:13px">{@msg}</span>
    </div>
    """
  end

  defp outcome_variant(:ok), do: "ok"
  defp outcome_variant(:error), do: "bad"
  defp outcome_variant(_), do: "info"

  defp outcome_label(:ok), do: gettext("Done")
  defp outcome_label(:error), do: gettext("Refused")
  defp outcome_label(_), do: gettext("Noted")

  attr :runs, :list, required: true
  attr :runs_error, :boolean, default: false
  attr :base, :string, required: true

  defp run_list(assigns) do
    ~H"""
    <div class="card" id="agent-run-list" style="padding:16px">
      <h3 style="margin:0 0 8px;font-size:14px">{gettext("Agent runs")}</h3>

      <.error_state :if={@runs_error} class="agent-runs-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />

      <%= if @runs == [] and not @runs_error do %>
        <.empty_state
          title={gettext("No agent runs yet")}
          body={gettext("An agent run appears here as soon as one starts. Runs are multi-step, budgeted, and every write is proposed for a human to approve — never executed by the agent.")}
          icon="◎"
        />
      <% else %>
        <ul style="list-style:none;margin:0;padding:0">
          <li :for={r <- @runs} class="agent-run-row" id={"agent-run-#{r.id}"} style="padding:8px 0;border-bottom:1px solid var(--line,#222)">
            <.pill variant={state_variant(r.state)}><span class="agent-run-state">{Samen.UI.Names.name(r.state)}</span></.pill>
            <span class="agent-run-name" style="margin-left:8px">{r.agent}</span>
            <span style="margin-left:8px;color:var(--muted);font-size:12px">
              {gettext("turn %{current_turn}/%{max_turns} · tools %{tool_calls_used}/%{max_tool_calls}", current_turn: r.current_turn, max_turns: r.max_turns, tool_calls_used: r.tool_calls_used, max_tool_calls: r.max_tool_calls)}
            </span>
            <a href={"#{@base}/agents/#{r.id}"} id={"agent-open-#{r.id}"} style="margin-left:8px;font-size:12px">{gettext("Open →")}</a>
          </li>
        </ul>
      <% end %>
    </div>
    """
  end

  attr :detail, :map, required: true
  attr :base, :string, required: true

  defp run_detail(assigns) do
    assigns = assign(assigns, :run, assigns.detail.run)

    ~H"""
    <div class="card" id="agent-run-detail" data-state={@run.state} style="padding:16px">
      <div style="display:flex;align-items:center;gap:8px">
        <.pill variant={state_variant(@run.state)}><span id="agent-detail-state">{Samen.UI.Names.name(@run.state)}</span></.pill>
        <b>{@run.agent}</b>
        <span style="color:var(--muted);font-size:12px">
          {gettext("turn %{turn}/%{max_turns} · tool calls %{calls}/%{max_calls} · tokens %{input}/%{output}", turn: @run.current_turn, max_turns: @run.max_turns, calls: @run.tool_calls_used, max_calls: @run.max_tool_calls, input: @run.input_tokens_used, output: @run.output_tokens_used)}<span :if={Map.get(@run, :cached_input_tokens_used, 0) > 0} class="agent-cached-tokens"> {gettext("(+%{get} cached)", get: Map.get(@run, :cached_input_tokens_used, 0))}</span>
        </span>
        <a href={"#{@base}/agents"} id="agent-back" style="margin-left:auto;font-size:12px">{gettext("← All runs")}</a>
      </div>

      <.honesty_note run={@run} />

      <div :if={@run.state in [:queued, :running]} style="margin-top:10px">
        <.button variant="secondary" phx-click="cancel" phx-value-id={@run.id} id="agent-cancel" busy_text={gettext("Stopping…")}>
          {gettext("Stop after the current step")}
        </.button>
        <span style="margin-left:8px;color:var(--muted);font-size:12px">
          {gettext("Cancellation is honoured at the next turn boundary — an in-flight step finishes.")}
        </span>
      </div>

      <.error_state :if={Map.get(@detail, :approval_failed, false)} class="agent-approval-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
      <.decision_card :if={@detail.approval} approval={@detail.approval} provenance={@detail.provenance} />

      <div id="agent-transcript" style="margin-top:16px">
        <h4 style="margin:0 0 6px;font-size:13px">{gettext("Transcript")}</h4>
        <p style="margin:0 0 8px;color:var(--muted);font-size:12px">
          {gettext("Vault-routed. An agent run is masked-only toward the model on every plane (ADR-047 §4.4) — this panel resolves on YOUR plane.")}
        </p>
        <pre id="agent-transcript-goal" style="white-space:pre-wrap;margin:0 0 8px">{@detail.goal}</pre>
        <ol style="margin:0;padding-left:18px">
          <li :for={line <- @detail.lines} class="agent-transcript-line" style="font-size:13px">{line}</li>
        </ol>
      </div>

      <div id="agent-turn-log" style="margin-top:16px">
        <h4 style="margin:0 0 6px;font-size:13px">{gettext("Turns")}</h4>
        <.error_state :if={Map.get(@detail, :turns_failed, false)} class="agent-turns-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
        <.data_table :if={@detail.turns != []}>
          <:head>
            <th>#</th>
            <th>{gettext("Status")}</th>
            <th>{gettext("Tool")}</th>
            <th>{gettext("Arg keys")}</th>
            <th>{gettext("Error")}</th>
            <th>{gettext("Tokens")}</th>
            <th>{gettext("Provider")}</th>
          </:head>
          <tr :for={t <- @detail.turns} class="agent-turn-row" id={"agent-turn-#{t.id}"}>
            <td>{t.turn_index}</td>
            <td class="t-status">{Samen.UI.Names.name(t.status)}</td>
            <td class="t-tool">{t.tool_kind || "—"}</td>
            <td class="t-argkeys mono">{Enum.join(t.arg_keys, ", ")}</td>
            <td class="t-error" style="color:#B42318">{t.error_kind || ""}</td>
            <td>{t.input_tokens}/{t.output_tokens}<span :if={Map.get(t, :cached_input_tokens, 0) > 0} class="t-cached"> {gettext("+%{count} cached", count: Map.get(t, :cached_input_tokens, 0))}</span></td>
            <td>
              {t.provider || "—"}
              <.pill :if={t.simulated} variant="warn"><span class="agent-sim-badge">{gettext("SIMULATED — not a real model")}</span></.pill>
            </td>
          </tr>
        </.data_table>
        <.empty_state :if={@detail.turns == [] and not Map.get(@detail, :turns_failed, false)} title={gettext("No turns yet")} body={gettext("The first turn will appear once the run starts.")} icon="·" />
      </div>
    </div>
    """
  end

  attr :run, :map, required: true

  # The honest terminal copy, driven by the persisted state — never a promoted last turn.
  defp honesty_note(%{run: %{state: :budget_exhausted}} = assigns) do
    ~H"""
    <div class="card" id="agent-honesty" data-state="budget_exhausted" style="padding:10px;margin-top:10px">
      <.pill variant="warn">{gettext("Stopped at a budget")}</.pill>
      <span style="margin-left:8px;font-size:13px">
        <.sentence text={gettext("Stopped at the turn/token budget — <b>this is not a partial answer</b>. Nothing below is being offered as a result (%{reason}).", reason: @run.error_kind)} />
      </span>
    </div>
    """
  end

  defp honesty_note(%{run: %{state: :expired}} = assigns) do
    ~H"""
    <div class="card" id="agent-honesty" data-state="expired" style="padding:10px;margin-top:10px">
      <.pill variant="warn">{gettext("Proposal expired")}</.pill>
      <span style="margin-left:8px;font-size:13px">
        <.sentence text={gettext("The write proposal's deadline passed with no decision. The pending approval was withdrawn and <b>nothing was executed</b>.")} />
      </span>
    </div>
    """
  end

  defp honesty_note(%{run: %{state: :rejected}} = assigns) do
    ~H"""
    <div class="card" id="agent-honesty" data-state="rejected" style="padding:10px;margin-top:10px">
      <.pill variant="warn">{gettext("Proposal rejected")}</.pill>
      <span style="margin-left:8px;font-size:13px">{gettext("A reviewer refused the proposed write. Nothing was executed.")}</span>
    </div>
    """
  end

  defp honesty_note(%{run: %{state: :failed}} = assigns) do
    ~H"""
    <div class="card" id="agent-honesty" data-state="failed" style="padding:10px;margin-top:10px">
      <.pill variant="bad">{gettext("Failed")}</.pill>
      <span style="margin-left:8px;font-size:13px">
        <.sentence text={gettext("The run stopped: <reason/>. No answer is shown (payload-free, EG6).")}>
          <:tag name="reason"><span id="agent-error-kind">{Samen.UI.Names.name(@run.error_kind)}</span></:tag>
        </.sentence>
      </span>
    </div>
    """
  end

  defp honesty_note(%{run: %{state: :cancelled}} = assigns) do
    ~H"""
    <div class="card" id="agent-honesty" data-state="cancelled" style="padding:10px;margin-top:10px">
      <.pill variant="mut">{gettext("Cancelled")}</.pill>
      <span style="margin-left:8px;font-size:13px">{gettext("Stopped at a turn boundary. The in-flight step was allowed to finish.")}</span>
    </div>
    """
  end

  defp honesty_note(assigns) do
    ~H"""
    <div id="agent-honesty" data-state={@run.state}></div>
    """
  end

  attr :approval, :any, required: true
  attr :provenance, :any, default: nil

  defp decision_card(assigns) do
    ~H"""
    <div class="card" id="agent-decision-card" data-approval={@approval.id} style="padding:14px;margin-top:14px;border-color:#F0B429">
      <div style="display:flex;align-items:center;gap:8px">
        <.pill variant="warn"><span id="agent-decision-badge">{gettext("Awaiting your decision")}</span></.pill>
        <span style="color:var(--muted);font-size:12px">
          {gettext("The agent PROPOSED this write. It has not run, and it cannot run without a decision from a person who is not the requester (ADR-043 §6.2).")}
        </span>
      </div>

      <dl :if={@provenance} id="agent-decision-provenance" style="margin:10px 0 0;font-size:13px">
        <div><dt style="display:inline;color:var(--muted)">{gettext("tool:")}</dt> <dd style="display:inline;margin:0" id="prov-tool">{@provenance.tool_kind}</dd></div>
        <div><dt style="display:inline;color:var(--muted)">{gettext("turn:")}</dt> <dd style="display:inline;margin:0" id="prov-turn">{@provenance.turn_index}</dd></div>
        <div><dt style="display:inline;color:var(--muted)">{gettext("arg keys:")}</dt> <dd style="display:inline;margin:0" id="prov-argkeys" class="mono">{Enum.join(@provenance.arg_keys, ", ")}</dd></div>
        <div><dt style="display:inline;color:var(--muted)">{gettext("args digest:")}</dt> <dd style="display:inline;margin:0" id="prov-digest" class="mono">{@provenance.args_digest}</dd></div>
      </dl>

      <p style="margin:8px 0 0;color:var(--muted);font-size:12px">
        <.sentence text={gettext("Only key NAMES and a digest are recorded on the approval — never argument values (INV-1). Approving executes the write <b>as you</b>, once, inside the decision; the digest binds it to exactly this proposal. Deadline: <deadline/>.")}>
          <:tag name="deadline"><span id="agent-decision-deadline">{@approval.deadline_at && Samen.Format.datetime(@approval.deadline_at, zone_name: true)}</span></:tag>
        </.sentence>
      </p>

      <div style="margin-top:10px;display:flex;gap:8px">
        <.button variant="primary" phx-click="approve" phx-value-id={@approval.id} id="agent-approve" busy_text={gettext("Working…")}
          data-confirm={gettext("Approve this write? It will execute once, as you.")}>
          {gettext("Approve + execute")}
        </.button>
        <.button variant="secondary" phx-click="reject" phx-value-id={@approval.id} id="agent-reject" busy_text={gettext("Working…")}>
          {gettext("Reject")}
        </.button>
      </div>
    </div>
    """
  end

  defp state_variant(:succeeded), do: "ok"
  defp state_variant(:running), do: "info"
  defp state_variant(:queued), do: "info"
  defp state_variant(:awaiting_approval), do: "warn"
  defp state_variant(:budget_exhausted), do: "warn"
  defp state_variant(:expired), do: "warn"
  defp state_variant(:rejected), do: "warn"
  defp state_variant(:failed), do: "bad"
  defp state_variant(_), do: "mut"
end
